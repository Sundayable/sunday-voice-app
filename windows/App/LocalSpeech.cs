using System.Security.Cryptography;
using System.Text;
using Whisper.net;
using Whisper.net.LibraryLoader;

namespace SundayVoice;

internal sealed class LocalSpeech(HttpClient http) : IDisposable
{
    private static readonly string Model = Path.Combine(Settings.Folder, "models", "ggml-base.bin");
    private const string ModelUrl = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin";
    private const string ModelHash = "60ED5BC3DD14EEA856493D334349B405782DDCAF0028D4B5DF4088345FBA2EFE";
    private const int ModelBytes = 147_951_465;
    private static readonly string[] Languages = ["ko", "en"];
    private WhisperFactory? factory;

    internal bool IsReady => new FileInfo(Model) is { Exists: true, Length: ModelBytes };
    internal bool IsDownloading { get; private set; }
    internal static void ConfigureRuntime() => RuntimeOptions.RuntimeLibraryOrder =
        [RuntimeLibrary.Vulkan, RuntimeLibrary.Cpu, RuntimeLibrary.CpuNoAvx];

    internal async Task DownloadAsync(IProgress<int> progress, CancellationToken cancellation)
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
            int received = 0;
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

    internal async Task<string> TranscribeAsync(byte[] audio, CancellationToken cancellation)
    {
        if (!IsReady) throw new VoiceError("ModelNeeded");
        var samples = Audio.WhisperSamples(audio);
        factory ??= OpenModel();
        await using var processor = factory.CreateBuilder().WithLanguage("ko")
            .WithThreads(Math.Clamp(Environment.ProcessorCount / 2, 1, 4)).Build();
        var (detected, _) = processor.DetectLanguageWithProbability(samples, Languages);
        string language = detected == "en" ? "en" : "ko";
        string text = await DecodeAsync(language);
        if (!TextCleanup.IsSupported(text) && audio.Length >= Audio.CaptureRate * sizeof(short) * 0.8)
            text = await DecodeAsync(language == "ko" ? "en" : "ko");
        return TextCleanup.IsSupported(text) ? TextCleanup.Finish(text) : "";

        async Task<string> DecodeAsync(string requested)
        {
            processor.ChangeLanguage(requested);
            var output = new StringBuilder();
            await foreach (var segment in processor.ProcessAsync(samples, cancellation)) output.Append(segment.Text);
            return output.ToString();
        }
    }

    private static WhisperFactory OpenModel()
    {
        try { return WhisperFactory.FromPath(Model); }
        catch (Exception error) when (RuntimeOptions.LoadedLibrary == RuntimeLibrary.Vulkan
            && error is InvalidOperationException or WhisperModelLoadException)
        {
            return WhisperFactory.FromPath(Model, new WhisperFactoryOptions { UseGpu = false });
        }
    }

    public void Dispose() => factory?.Dispose();
}
