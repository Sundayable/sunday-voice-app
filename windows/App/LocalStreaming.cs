namespace SundayVoice;

/// Pause-aware PCM chunker for Free Local Mode streaming dictation, ported from the Mac
/// LocalStreamingChunker (0.3.40) with the same timing: chunks of at least 10 s close at a 0.30 s
/// pause, and anything reaching 22 s splits at the quietest 50 ms frame in the last 3 s.
/// Windows captures 48 kHz mono Int16 (96,000 bytes per second).
internal sealed class LocalStreamingChunker
{
    internal const int BytesPerSecond = Audio.CaptureRate * sizeof(short);
    private const int Frame = BytesPerSecond / 20; // 50 ms
    internal const int MinimumTailBytes = BytesPerSecond / 10; // 0.1 s
    internal const double EarlyDetectSpeechSeconds = 1.5;
    private readonly int minChunkBytes, maxChunkBytes, pauseQuietBytes, valleySearchBytes, earlyDetectSpeechBytes;
    private readonly double quietThreshold;
    private readonly MemoryStream buffer = new();
    private int quietBytes;
    private int speechStartOffset = -1;
    private int speechBytes;
    private bool earlyDetectTaken;

    internal int Committed { get; private set; }

    internal LocalStreamingChunker(double minChunkSeconds = 10, double maxChunkSeconds = 22, double pauseQuietSeconds = 0.30,
        double quietAmplitudeThreshold = 140, double valleySearchSeconds = 3, double earlyDetectSpeechSeconds = EarlyDetectSpeechSeconds)
    {
        minChunkBytes = Math.Max(MinimumTailBytes, Even((int)(minChunkSeconds * BytesPerSecond)));
        maxChunkBytes = Math.Max(minChunkBytes, Even((int)(maxChunkSeconds * BytesPerSecond)));
        pauseQuietBytes = Math.Max(Frame, Even((int)(pauseQuietSeconds * BytesPerSecond)));
        valleySearchBytes = Math.Max(Frame, Even((int)(valleySearchSeconds * BytesPerSecond)));
        earlyDetectSpeechBytes = Math.Max(Frame, Even((int)(earlyDetectSpeechSeconds * BytesPerSecond)));
        quietThreshold = quietAmplitudeThreshold;
    }

    /// Appends live PCM and returns zero or more chunks ready to transcribe.
    internal List<byte[]> Append(ReadOnlySpan<byte> pcm)
    {
        var emitted = new List<byte[]>();
        for (int offset = 0; offset < pcm.Length; offset += Frame)
        {
            var slice = pcm.Slice(offset, Math.Min(Frame, pcm.Length - offset));
            int frameStart = (int)buffer.Length;
            buffer.Write(slice);
            if (MeanAbs(slice) < quietThreshold)
            {
                quietBytes += slice.Length;
            }
            else
            {
                quietBytes = 0;
                if (speechStartOffset < 0) speechStartOffset = frameStart;
                speechBytes += slice.Length;
            }
            if (buffer.Length >= minChunkBytes && quietBytes >= pauseQuietBytes)
            {
                emitted.Add(buffer.ToArray());
                Reset();
                Committed++;
            }
            else if (buffer.Length >= maxChunkBytes)
            {
                byte[] all = buffer.ToArray();
                int split = LowestEnergySplit(all, Math.Min(valleySearchBytes, all.Length - minChunkBytes / 2));
                if (split > 0) { emitted.Add(all[..split]); Committed++; }
                Reset();
                buffer.Write(all.AsSpan(split));
            }
        }
        return emitted;
    }

    /// Returns a one-time snapshot starting at the first active speech frame once enough speech
    /// has accumulated to run background language detection while the user is still talking.
    internal byte[]? TryTakeLanguagePrefix()
    {
        if (earlyDetectTaken || Committed > 0 || speechStartOffset < 0 || speechBytes < earlyDetectSpeechBytes)
            return null;
        earlyDetectTaken = true;
        byte[] all = buffer.ToArray();
        return speechStartOffset == 0 ? all : all[speechStartOffset..];
    }

    /// Remaining tail on key release. Tiny trailing noise after committed chunks is dropped.
    internal byte[]? Finish()
    {
        byte[] tail = buffer.ToArray();
        Reset();
        if (tail.Length == 0 || (Committed > 0 && tail.Length < MinimumTailBytes)) return null;
        return tail;
    }

    private void Reset()
    {
        buffer.SetLength(0);
        quietBytes = 0;
        speechStartOffset = -1;
        speechBytes = 0;
    }

    internal static double MeanAbs(ReadOnlySpan<byte> pcm)
    {
        int count = pcm.Length / 2;
        if (count == 0) return 0;
        long sum = 0;
        for (int i = 0; i < count; i++) sum += Math.Abs((int)BitConverter.ToInt16(pcm.Slice(i * 2, 2)));
        return (double)sum / count;
    }

    internal static int LowestEnergySplit(byte[] pcm, int searchTailBytes)
    {
        int total = Even(pcm.Length);
        if (searchTailBytes < Frame || total <= Frame) return total;
        int best = total;
        double bestEnergy = double.MaxValue;
        for (int pos = Math.Max(0, Even(total - searchTailBytes)); pos + Frame <= total; pos += Frame)
        {
            double energy = MeanAbs(pcm.AsSpan(pos, Frame));
            if (energy < bestEnergy) { bestEnergy = energy; best = Even(pos + Frame / 2); }
        }
        return Math.Max(Frame, Math.Min(total, best));
    }

    private static int Even(int n) => n & ~1;
}

/// Transcribes committed chunks on a serialized background worker while the user keeps speaking,
/// and detects the {ko, en} language once on the first speech prefix so key release skips the
/// extra encoder pass (and wakes an idle discrete GPU before speech ends). Any chunk error makes
/// the caller fall back to the full audio.
internal sealed class LocalStreamingSession(ILocalTranscriber speech, string language, CancellationToken cancellation)
{
    private readonly LocalStreamingChunker chunker = new();
    private readonly object gate = new();
    private readonly List<string> texts = [];
    private Task worker = Task.CompletedTask;
    private string? resolvedLanguage = language is "ko" or "en" ? language : null;
    private volatile bool failed;

    internal bool Failed => failed;

    /// Called on the capture thread with each new PCM buffer.
    internal void Append(byte[] pcm, int count)
    {
        if (failed) return;
        lock (gate)
        {
            var chunks = chunker.Append(pcm.AsSpan(0, count));
            if (resolvedLanguage is null && chunks.Count == 0 && chunker.TryTakeLanguagePrefix() is { } prefix)
                EnqueueLanguageDetection(prefix);
            foreach (var chunk in chunks) Enqueue(chunk, null);
        }
    }

    /// Queues the tail and waits for every chunk. Returns null when streaming failed.
    internal async Task<string?> FinishAsync(IProgress<int>? progress)
    {
        lock (gate)
        {
            if (chunker.Finish() is { } tail) Enqueue(tail, progress);
        }
        try { await worker; }
        catch (OperationCanceledException) { throw; }
        catch (Exception) { failed = true; }
        if (failed) return null;
        return string.Join(" ", texts.Where(t => t.Length > 0));
    }

    private void EnqueueLanguageDetection(byte[] prefix)
    {
        worker = worker.ContinueWith(async previous =>
        {
            if (previous.IsFaulted || failed || resolvedLanguage is not null) return;
            try
            {
                string? detected = await speech.DetectLanguageAsync(prefix, cancellation);
                if (detected is "ko" or "en") resolvedLanguage = detected;
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception) { /* Non-fatal: TranscribeAsync falls back to auto-detection. */ }
        }, cancellation, TaskContinuationOptions.None, TaskScheduler.Default).Unwrap();
    }

    private void Enqueue(byte[] chunk, IProgress<int>? progress)
    {
        worker = worker.ContinueWith(async previous =>
        {
            if (previous.IsFaulted) { failed = true; return; }
            if (failed || chunk.Length < Audio.MinBytes / 2) return;
            try
            {
                string activeLanguage = resolvedLanguage ?? language;
                texts.Add(await speech.TranscribeAsync(chunk, activeLanguage, progress, cancellation));
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception) { failed = true; }
        }, cancellation, TaskContinuationOptions.None, TaskScheduler.Default).Unwrap();
    }
}
