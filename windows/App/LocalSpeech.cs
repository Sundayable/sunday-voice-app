using System.Security.Cryptography;
using System.Text;
using Whisper.net;
using Whisper.net.LibraryLoader;
using Whisper.net.Logger;

namespace SundayVoice;

internal interface ILocalTranscriber : IDisposable
{
    string EngineName { get; }
    bool IsReady { get; }
    bool IsDownloading { get; }
    bool Prewarmed { get; }
    Task DownloadAsync(IProgress<int> progress, CancellationToken cancellation);
    Task PrewarmAsync(string language, CancellationToken cancellation);
    Task<string> TranscribeAsync(byte[] audio, string language, IProgress<int>? progress, CancellationToken cancellation);
    /// Optional early {ko, en} language detection on a live speech prefix while the user is still speaking.
    /// Returns null when the engine handles detection in a single pass or does not support early detection.
    Task<string?> DetectLanguageAsync(byte[] audio, CancellationToken cancellation) => Task.FromResult<string?>(null);
}

/// A checksum-pinned whisper.cpp model from ggerganov/whisper.cpp on Hugging Face.
internal sealed record LocalModel(string File, string Sha256, long Bytes, string Name, bool FlashAttention, bool MixedPrompt = false)
{
    /// Small first download that runs anywhere (CPU fallback for PCs without a discrete GPU).
    internal static readonly LocalModel Base = new("ggml-base.bin", "60ED5BC3DD14EEA856493D334349B405782DDCAF0028D4B5DF4088345FBA2EFE", 147_951_465, "Whisper base", false);
    /// Same model family as the Mac app; used when a discrete GPU is available.
    internal static readonly LocalModel Turbo = new("ggml-large-v3-turbo-q5_0.bin", "394221709CD5AD1F40C46E6031CA61BCE88931E6E088C188294C6D5A55FFA7E2", 574_041_195, "Whisper large-v3-turbo", true, MixedPrompt: true);

    /// A short Korean + English initial prompt. Measured on DanDesktop, it keeps large-v3-turbo from
    /// dropping whole English sentences while Korean is pinned (60 s mixed clip: WER 41.7% -> 19.4%).
    /// It hurt the base model, so base decodes without it.
    internal const string Prompt = "내일 회의 Google Meet 링크를 Slack으로 보내 주세요. Please send me the updated file.";
    internal string Url => $"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/{File}";
}

internal sealed class LocalSpeech(HttpClient http, LocalModel? choice = null, string? folder = null, bool cpuOnly = false) : ILocalTranscriber
{
    private readonly LocalModel model = choice ?? LocalModel.Base;
    private readonly Dictionary<string, WhisperProcessor> processors = [];
    private IProgress<int>? currentProgress;
    internal LocalModel Choice => model;
    public string EngineName => model.Name;
    private string Model => Path.Combine(folder ?? Path.Combine(Settings.Folder, "models"), model.File);
    private string ModelUrl => model.Url;
    internal string ModelPath => Model;
    private string ModelHash => model.Sha256;
    private long ModelBytes => model.Bytes;
    private readonly SemaphoreSlim gate = new(1, 1);
    private WhisperFactory? factory;

    public bool IsReady => new FileInfo(Model) is { Exists: true } info && info.Length == ModelBytes;
    public bool Prewarmed { get; private set; }
    public bool IsDownloading { get; private set; }
    internal static void ConfigureRuntime() => RuntimeOptions.RuntimeLibraryOrder =
        [RuntimeLibrary.Vulkan, RuntimeLibrary.Cpu, RuntimeLibrary.CpuNoAvx];

    public async Task DownloadAsync(IProgress<int> progress, CancellationToken cancellation)
    {
        if (IsReady || IsDownloading) return;
        IsDownloading = true;
        string staging = Model + ".download";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(Model)!);
            using var response = await http.GetAsync(ModelUrl, HttpCompletionOption.ResponseHeadersRead, cancellation);
            response.EnsureSuccessStatusCode();
            await using var source = await response.Content.ReadAsStreamAsync(cancellation);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            long received = 0;
            await using (var file = File.Create(staging, 64 * 1024, FileOptions.Asynchronous))
            {
                byte[] buffer = new byte[64 * 1024];
                int count;
                int latestPercent = -1;
                while ((count = await source.ReadAsync(buffer, cancellation)) > 0)
                {
                    received += count;
                    if (received > ModelBytes) throw new InvalidDataException();
                    hash.AppendData(buffer, 0, count);
                    await file.WriteAsync(buffer.AsMemory(0, count), cancellation);
                    int percent = (int)(received * 100L / ModelBytes);
                    if (percent == latestPercent) continue;
                    progress.Report(percent);
                    latestPercent = percent;
                }
            }
            if (received != ModelBytes || Convert.ToHexString(hash.GetHashAndReset()) != ModelHash)
                throw new InvalidDataException();
            File.Move(staging, Model, overwrite: true);
        }
        finally
        {
            IsDownloading = false;
            File.Delete(staging);
        }
    }

    internal static readonly string[] AllowedLanguages = ["ko", "en"];

    /// Explicit English mode pins "en"; "original / as spoken" always uses "auto" (restricted to
    /// Korean + English via DetectLanguageWithProbability) so an English UI never forces Korean speech
    /// into broken English translation (Mac 0.3.41 parity).
    internal static string ResolveActionLanguage(VoiceAction action) =>
        action == VoiceAction.English ? "en" : "auto";

    /// Startup GPU prewarm language only — never used to force-pin dictation output language.
    internal static string PrewarmLanguage(string preference) => preference switch
    {
        "ko" => "ko",
        "en" => "en",
        _ when Strings.Korean => "ko",
        _ when InputLanguage.InstalledInputLanguages.Cast<InputLanguage>().Any(l => l.Culture.TwoLetterISOLanguageName == "ko") => "ko",
        _ => "ko"
    };

    internal static string ChooseDetectedLanguage(string? detected) =>
        string.Equals(detected, "en", StringComparison.OrdinalIgnoreCase) ? "en" : "ko";

    internal static bool ShouldUseMixedPrompt(LocalModel choice, string language) =>
        choice.MixedPrompt && string.Equals(language, "ko", StringComparison.OrdinalIgnoreCase);

    public Task<string> TranscribeAsync(byte[] audio, string language, IProgress<int>? progress, CancellationToken cancellation) =>
        TranscribePinnedAsync(audio, language, progress, cancellation);

    public async Task<string?> DetectLanguageAsync(byte[] audio, CancellationToken cancellation)
    {
        if (!IsReady || audio.Length < Audio.MinBytes) return null;
        var samples = Audio.WhisperSamples(audio);
        await gate.WaitAsync(cancellation);
        try
        {
            cancellation.ThrowIfCancellationRequested();
            return DetectAllowedLanguage(samples);
        }
        finally
        {
            gate.Release();
        }
    }

    /// Restricted {ko, en} language detection for "auto" (original / as spoken) followed by one
    /// decode in that detected language, or direct pinned decode for explicit "ko"/"en".
    internal async Task<string> TranscribePinnedAsync(byte[] audio, string language, IProgress<int>? progress, CancellationToken cancellation)
    {
        if (!IsReady) throw new VoiceError("ModelNeeded");
        var samples = Audio.WhisperSamples(audio);
        await gate.WaitAsync(cancellation);
        try
        {
            currentProgress = progress;
            string resolved = language is "ko" or "en"
                ? language
                : DetectAllowedLanguage(samples);
            // Stray characters from another script are removed instead of discarding the whole
            // decode, which used to drop entire 10-22 s streaming chunks.
            string text = TextCleanup.StripUnsupported(await DecodeAsync(Processor(resolved), samples, cancellation));
            if (!TextCleanup.IsSupported(text) && audio.Length >= Audio.CaptureRate * sizeof(short) * 0.8)
                text = TextCleanup.StripUnsupported(await DecodeAsync(Processor(resolved == "ko" ? "en" : "ko"), samples, cancellation));
            return TextCleanup.IsSupported(text) ? TextCleanup.Finish(text) : "";
        }
        finally
        {
            currentProgress = null;
            gate.Release();
        }
    }

    private string DetectAllowedLanguage(float[] samples)
    {
        var detector = Processor("ko");
        var (detected, _) = detector.DetectLanguageWithProbability(samples, AllowedLanguages);
        return ChooseDetectedLanguage(detected);
    }

    /// One reusable processor per language: building one allocates GPU state, so it is done once.
    /// No-context decoding keeps a phrase from repeating itself across segments.
    private WhisperProcessor Processor(string language)
    {
        if (processors.TryGetValue(language, out var cached)) return cached;
        factory ??= OpenModel();
        var builder = factory.CreateBuilder().WithLanguage(language).WithThreads(Threads).WithNoContext()
            .WithProgressHandler(percent => currentProgress?.Report(percent));
        if (ShouldUseMixedPrompt(model, language)) builder = builder.WithPrompt(LocalModel.Prompt);
        var processor = builder.Build();
        processors[language] = processor;
        return processor;
    }

    /// Vulkan device index of the first discrete GPU (null when only integrated graphics or CPU exist).
    /// whisper.cpp lists devices when the backend starts, e.g. "ggml_vulkan: 1 = NVIDIA ... | uma: 0".
    internal static int? DiscreteGpu { get; private set; }
    internal static bool GpuProbed { get; private set; }
    internal bool OnDiscreteGpu { get; private set; }

    /// Loads the model and runs a 1 s silent inference so the first real dictation does not pay
    /// for model load and GPU kernel setup (Mac 0.3.40 prewarm).
    public async Task PrewarmAsync(string language, CancellationToken cancellation)
    {
        if (!IsReady || Prewarmed) return;
        await gate.WaitAsync(cancellation);
        try
        {
            await DecodeAsync(Processor(language), new float[16_000], cancellation);
            Prewarmed = true;
        }
        finally { gate.Release(); }
    }

    private static int Threads => Math.Clamp(Environment.ProcessorCount / 2, 1, 8);

    private static async Task<string> DecodeAsync(WhisperProcessor processor, float[] samples, CancellationToken cancellation)
    {
        var output = new StringBuilder();
        await foreach (var segment in processor.ProcessAsync(samples, cancellation)) output.Append(segment.Text);
        return output.ToString();
    }

    private WhisperFactory OpenModel()
    {
        if (cpuOnly) return WhisperFactory.FromPath(Model, new WhisperFactoryOptions { UseGpu = false });
        var devices = new List<string>();
        using (LogProvider.AddLogger((_, message) => { if (message?.Contains("ggml_vulkan: ") == true) lock (devices) devices.Add(message); }))
        {
            try
            {
                var probe = WhisperFactory.FromPath(Model, new WhisperFactoryOptions { UseGpu = true, GpuDevice = DiscreteGpu ?? 0, UseFlashAttention = model.FlashAttention && DiscreteGpu is not null });
                if (!GpuProbed)
                {
                    GpuProbed = true;
                    lock (devices) DiscreteGpu = ParseDiscrete(devices);
                    if (ShouldReloadForDiscreteGpu(DiscreteGpu, model.FlashAttention))
                    {
                        probe.Dispose();
                        probe = WhisperFactory.FromPath(Model, new WhisperFactoryOptions { UseGpu = true, GpuDevice = DiscreteGpu!.Value, UseFlashAttention = model.FlashAttention });
                    }
                }
                OnDiscreteGpu = DiscreteGpu is not null && RuntimeOptions.LoadedLibrary == RuntimeLibrary.Vulkan;
                if (!OnDiscreteGpu && RuntimeOptions.LoadedLibrary == RuntimeLibrary.Vulkan)
                {
                    // Integrated graphics only: whisper.cpp on the CPU is faster than on the iGPU.
                    probe.Dispose();
                    return WhisperFactory.FromPath(Model, new WhisperFactoryOptions { UseGpu = false });
                }
                return probe;
            }
            catch (Exception error) when (error is InvalidOperationException or WhisperModelLoadException)
            {
                OnDiscreteGpu = false;
                return WhisperFactory.FromPath(Model, new WhisperFactoryOptions { UseGpu = false });
            }
        }
    }

    internal static bool ShouldReloadForDiscreteGpu(int? found, bool flashAttention) =>
        found is { } device && (device != 0 || flashAttention);

    internal static int? ParseDiscrete(IEnumerable<string> lines)
    {
        foreach (string line in lines.SelectMany(l => l.Split('\n')))
        {
            var match = System.Text.RegularExpressions.Regex.Match(line, @"ggml_vulkan: (\d+) = .*\| uma: 0");
            if (match.Success) return int.Parse(match.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture);
        }
        return null;
    }

    public void Dispose()
    {
        foreach (var processor in processors.Values) processor.Dispose();
        processors.Clear();
        factory?.Dispose();
        gate.Dispose();
    }
}
