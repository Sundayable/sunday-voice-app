using System.Buffers.Binary;
using NAudio.Wave;

namespace SundayVoice;

internal static class Audio
{
    internal const int CaptureRate = 48_000;
    internal const int MaxSeconds = 30; // cloud: the server one-shot transcription limit
    internal const int LocalMaxSeconds = 10 * 60; // local: same 10-minute cap as the Mac app
    internal const int MaxBytes = CaptureRate * sizeof(short) * MaxSeconds;
    internal const int MinBytes = CaptureRate * sizeof(short) / 4;

    internal static byte[] CloudPcm(byte[] capture)
    {
        var output = new byte[capture.Length / 4 * 2];
        for (int i = 0; i < output.Length; i += 2)
        {
            int sample = BinaryPrimitives.ReadInt16LittleEndian(capture.AsSpan(i * 2))
                + BinaryPrimitives.ReadInt16LittleEndian(capture.AsSpan(i * 2 + 2));
            BinaryPrimitives.WriteInt16LittleEndian(output.AsSpan(i), (short)(sample / 2));
        }
        return output;
    }

    internal static float[] WhisperSamples(byte[] capture)
    {
        var output = new float[capture.Length / 6];
        for (int i = 0; i < output.Length; i++)
        {
            int sample = BinaryPrimitives.ReadInt16LittleEndian(capture.AsSpan(i * 6))
                + BinaryPrimitives.ReadInt16LittleEndian(capture.AsSpan(i * 6 + 2))
                + BinaryPrimitives.ReadInt16LittleEndian(capture.AsSpan(i * 6 + 4));
            output[i] = sample / (3f * 32768f);
        }
        return output;
    }
}

internal sealed class Microphone : IDisposable
{
    private readonly WaveInEvent input;
    private readonly MemoryStream audio = new();
    private readonly TaskCompletionSource<byte[]> stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);

    /// Raised on the capture thread with the peak level (0–1) of each 30 ms buffer.
    internal event Action<float>? Level;
    /// Raised on the capture thread with each accepted PCM buffer (for streaming local ASR).
    internal event Action<byte[], int>? Data;
    private readonly int maxBytes;

    internal Microphone(int device = -1, int maxSeconds = Audio.MaxSeconds)
    {
        maxBytes = Audio.CaptureRate * sizeof(short) * maxSeconds;
        input = new WaveInEvent
        {
            DeviceNumber = device >= 0 && device < WaveInEvent.DeviceCount ? device : -1,
            WaveFormat = new WaveFormat(Audio.CaptureRate, 16, 1),
            BufferMilliseconds = 30,
            NumberOfBuffers = 3
        };
        input.DataAvailable += (_, args) =>
        {
            int allowed = Math.Max(0, Math.Min(args.BytesRecorded, maxBytes - (int)audio.Length));
            audio.Write(args.Buffer, 0, allowed);
            if (allowed > 0) Data?.Invoke(args.Buffer, allowed);
            if (Level is null) return;
            int peak = 0;
            for (int i = 0; i + 1 < args.BytesRecorded; i += 2)
                peak = Math.Max(peak, Math.Abs((int)BinaryPrimitives.ReadInt16LittleEndian(args.Buffer.AsSpan(i))));
            Level(Math.Min(1f, MathF.Sqrt(peak / 32768f) * 1.15f));
        };
        input.RecordingStopped += (_, args) =>
        {
            if (args.Exception is { } error) stopped.TrySetException(error);
            else stopped.TrySetResult(audio.ToArray());
        };
    }

    internal Task<byte[]> Completion => stopped.Task;

    internal static string[] DeviceNames()
    {
        var names = new string[WaveInEvent.DeviceCount];
        for (int i = 0; i < names.Length; i++)
        {
            try { names[i] = WaveInEvent.GetCapabilities(i).ProductName; }
            catch (NAudio.MmException) { names[i] = $"#{i + 1}"; }
        }
        return names;
    }
    internal void Start() => input.StartRecording();
    internal void Stop() => input.StopRecording();

    public void Dispose()
    {
        input.Dispose();
        audio.Dispose();
    }
}
