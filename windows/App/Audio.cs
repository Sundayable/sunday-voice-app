using System.Buffers.Binary;
using NAudio.Wave;

namespace SundayVoice;

internal static class Audio
{
    internal const int CaptureRate = 48_000;
    internal const int MaxSeconds = 30;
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
    private readonly WaveInEvent input = new()
    {
        DeviceNumber = -1,
        WaveFormat = new WaveFormat(Audio.CaptureRate, 16, 1),
        BufferMilliseconds = 30,
        NumberOfBuffers = 3
    };
    private readonly MemoryStream audio = new();
    private readonly TaskCompletionSource<byte[]> stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal Microphone()
    {
        input.DataAvailable += (_, args) =>
        {
            int allowed = Math.Min(args.BytesRecorded, Audio.MaxBytes - (int)audio.Length);
            audio.Write(args.Buffer, 0, allowed);
        };
        input.RecordingStopped += (_, args) =>
        {
            if (args.Exception is { } error) stopped.TrySetException(error);
            else stopped.TrySetResult(audio.ToArray());
        };
    }

    internal Task<byte[]> Completion => stopped.Task;
    internal void Start() => input.StartRecording();
    internal void Stop() => input.StopRecording();

    public void Dispose()
    {
        input.Dispose();
        audio.Dispose();
    }
}
