using System.Formats.Tar;
using System.IO.Compression;
using System.Security.Cryptography;

namespace SundayVoice;

/// Checksum-pinned Cohere Transcribe 2 Nano GGUF model (Apache 2.0).
internal sealed record CohereModel(string File, string Sha256, long Bytes, string Name, string Url)
{
    internal static readonly CohereModel NanoQ8 = new(
        "cohere-transcribe-2-nano-q8_0.gguf",
        "190D17C4CC5EB57CEA55D4B8DAE41EC1C033C6F7E8A7BD1EFCD526D0CC4E9037",
        504_498_240,
        "Cohere Transcribe 2 Nano",
        "https://huggingface.co/cstr/cohere-transcribe-2.0-nano-GGUF/resolve/main/cohere-transcribe-2-nano-q8_0.gguf");
}

internal sealed record PinnedBinary(string FileName, long Bytes, string Sha256);

/// Checksum-pinned CrispASR v0.8.57 native Windows x64 runtime archives (MIT).
/// Downloaded on demand only when the user opts into the Beta Cohere engine so the base installer
/// stays compact and adds zero unsigned native binaries for default Whisper users.
internal sealed record CrispAsrRuntime(
    string Variant,
    string Version,
    string ArchiveUrl,
    long ArchiveBytes,
    string ArchiveSha256,
    IReadOnlyList<PinnedBinary> Binaries)
{
    internal const string PinnedVersion = "0.8.57";

    internal static readonly CrispAsrRuntime Vulkan = new(
        "vulkan",
        PinnedVersion,
        "https://github.com/CrispStrobe/CrispASR/releases/download/v0.8.57/libcrispasr-windows-x86_64-vulkan.tar.gz",
        92_763_105,
        "33240CB3BAA9631792E041FDB8D6F0579623235586BF88715B7509AF57FEECAD",
        [
            new("crispasr.dll", 19_220_992, "A9E08B297F16372D4CCFB8004783B84015E57EFEF39CF3BED02F09E61A951992"),
            new("ggml.dll", 62_464, "785B51472ECE2752AFFA688D3D2B7AC0EF9E69E31FC9FD658C17B08CB348179B"),
            new("ggml-base.dll", 738_816, "BF428D2E90E195EADCC1E92954A3E5CDB449FFCAE1C6AE977B299776E585CA24"),
            new("ggml-cpu.dll", 1_182_208, "C88F117874B46E6D5A6314171EEA34315DC810D8FD202AED45665A2FAD080914"),
            new("ggml-vulkan.dll", 45_093_888, "AB7AB0D82B3906E153F725706EED234C5CFB1203AE5BA79D938475590D976CF4"),
        ]);

    internal static readonly CrispAsrRuntime Cpu = new(
        "cpu",
        PinnedVersion,
        "https://github.com/CrispStrobe/CrispASR/releases/download/v0.8.57/libcrispasr-windows-x86_64.tar.gz",
        64_919_478,
        "AA4A979D236F522F8E87EDAE334FE90C9B9656FE479B8E6B57388A901638F6C9",
        [
            new("crispasr.dll", 19_220_992, "E97DFAB940F94EE76E47750335958C77953B6EF75AE51AA26E394C7FB68F981E"),
            new("ggml.dll", 62_464, "B1C4ABC0B8E7B1836E5E5E5D07C7B81BB74A3D3EE757B9A82DC77B26C1CF123D"),
            new("ggml-base.dll", 738_816, "838A8AEAF2A09A747A3A715333AD3BBF41889ECCF05A111E29A053BA2671D1D1"),
            new("ggml-cpu.dll", 1_182_208, "6802773DA39870109D41DAA1C5834A6B3B8296A41CD166B1CFD212FA673798A1"),
        ]);
}

/// Opt-in Beta local speech engine powered by Cohere Transcribe 2 Nano (Q8_0 GGUF) over CrispASR.
/// Uses Vulkan when available and falls back cleanly to CPU; any native failure lets VoiceTray
/// fall back transparently to Whisper.net without dropping dictations.
internal sealed class CohereLocalSpeech : ILocalTranscriber
{
    /// Mean absolute float32 amplitude below which a clip is treated as silence before calling
    /// Cohere Nano (guards against short-silence hallucinations like "I'm not sure." on pure zeros).
    internal const float SilenceAmplitudeThreshold = 0.0025f;

    private readonly HttpClient http;
    private readonly CohereModel model;
    private readonly string modelsFolder;
    private readonly string enginesFolder;
    private readonly bool cpuOnly;
    private readonly ICrispAsrBackend backend;
    private readonly SemaphoreSlim gate = new(1, 1);
    private ICrispAsrSession? session;

    internal CohereLocalSpeech(
        HttpClient http,
        CohereModel? choice = null,
        string? modelsFolder = null,
        string? enginesFolder = null,
        bool cpuOnly = false,
        ICrispAsrBackend? backend = null)
    {
        this.http = http;
        model = choice ?? CohereModel.NanoQ8;
        this.modelsFolder = modelsFolder ?? Path.Combine(Settings.Folder, "models");
        this.enginesFolder = enginesFolder ?? Path.Combine(Settings.Folder, "engines", $"crispasr-{CrispAsrRuntime.PinnedVersion}");
        this.cpuOnly = cpuOnly;
        this.backend = backend ?? new CrispAsrNative.LiveBackend();
    }

    internal CohereModel Choice => model;
    internal string ModelPath => Path.Combine(modelsFolder, model.File);
    internal string? ActiveDevice { get; private set; }
    public bool Prewarmed { get; private set; }
    public bool IsDownloading { get; private set; }

    public string EngineName => ActiveDevice is { } dev
        ? $"{model.Name} (Beta · {dev})"
        : $"{model.Name} (Beta)";

    internal bool IsModelReady => new FileInfo(ModelPath) is { Exists: true } info && info.Length == model.Bytes;

    internal bool IsRuntimeReady => ResolveInstalledRuntime() is not null;

    public bool IsReady => IsModelReady && IsRuntimeReady;

    /// Total download size in MB (rounded) for the current PC's preferred runtime + model.
    internal int DownloadSizeMb => (int)Math.Round((PreferredRuntime().ArchiveBytes + model.Bytes) / 1_000_000.0);

    internal CrispAsrRuntime PreferredRuntime() =>
        !cpuOnly && backend.HasVulkanLoader ? CrispAsrRuntime.Vulkan : CrispAsrRuntime.Cpu;

    internal string RuntimeFolder(CrispAsrRuntime runtime) => Path.Combine(enginesFolder, runtime.Variant);

    internal (string Directory, bool SupportsGpu)? ResolveInstalledRuntime()
    {
        if (Environment.GetEnvironmentVariable("CRISPASR_LIBRARY_PATH") is { Length: > 0 } envPath)
        {
            string? dir = Directory.Exists(envPath) ? envPath : Path.GetDirectoryName(envPath);
            if (!string.IsNullOrEmpty(dir) && File.Exists(Path.Combine(dir, "crispasr.dll")))
                return (dir, !cpuOnly && backend.HasVulkanLoader && File.Exists(Path.Combine(dir, "ggml-vulkan.dll")));
        }

        if (!cpuOnly && backend.HasVulkanLoader)
        {
            string vkDir = RuntimeFolder(CrispAsrRuntime.Vulkan);
            if (HasPinnedBinaries(vkDir, CrispAsrRuntime.Vulkan)) return (vkDir, true);
            string bundledVk = Path.Combine(AppContext.BaseDirectory, "runtimes", "win-x64", "crispasr", "vulkan");
            if (HasPinnedBinaries(bundledVk, CrispAsrRuntime.Vulkan)) return (bundledVk, true);
        }

        string cpuDir = RuntimeFolder(CrispAsrRuntime.Cpu);
        if (HasPinnedBinaries(cpuDir, CrispAsrRuntime.Cpu)) return (cpuDir, false);
        string bundledCpu = Path.Combine(AppContext.BaseDirectory, "runtimes", "win-x64", "crispasr", "cpu");
        if (HasPinnedBinaries(bundledCpu, CrispAsrRuntime.Cpu)) return (bundledCpu, false);
        return null;
    }

    internal static bool HasPinnedBinaries(string directory, CrispAsrRuntime runtime)
    {
        if (!Directory.Exists(directory)) return false;
        foreach (var bin in runtime.Binaries)
        {
            var info = new FileInfo(Path.Combine(directory, bin.FileName));
            if (!info.Exists || info.Length != bin.Bytes) return false;
        }
        return true;
    }

    /// Maps Sunday Voice language hint to Cohere Transcribe 2 language parameter.
    /// Explicit English pins "en"; Korean/bilingual ("auto" or "ko") uses "auto" so mixed KO+EN
    /// utterances preserve both scripts without forced translation.
    internal static string MapLanguage(string language) =>
        string.Equals(language, "en", StringComparison.OrdinalIgnoreCase) ? "en" : "auto";

    internal static bool IsNearSilent(ReadOnlySpan<float> samples)
    {
        if (samples.Length == 0) return true;
        double sum = 0;
        for (int i = 0; i < samples.Length; i++) sum += Math.Abs(samples[i]);
        return (sum / samples.Length) < SilenceAmplitudeThreshold;
    }

    public async Task DownloadAsync(IProgress<int> progress, CancellationToken cancellation)
    {
        if (IsReady || IsDownloading) return;
        IsDownloading = true;
        try
        {
            bool needRuntime = !IsRuntimeReady;
            bool needModel = !IsModelReady;
            var runtime = PreferredRuntime();
            long totalBytes = (needRuntime ? runtime.ArchiveBytes : 0) + (needModel ? model.Bytes : 0);
            if (totalBytes <= 0) return;

            long completedBefore = 0;
            int latestPercent = -1;
            void ReportBytes(long stageBytes)
            {
                int percent = (int)Math.Clamp((completedBefore + stageBytes) * 100L / totalBytes, 0, 100);
                if (percent == latestPercent) return;
                latestPercent = percent;
                progress.Report(percent);
            }

            if (needRuntime)
            {
                await DownloadAndVerifyRuntimeAsync(runtime, ReportBytes, cancellation);
                completedBefore += runtime.ArchiveBytes;
            }
            if (needModel)
            {
                await DownloadAndVerifyFileAsync(http, model.Url, ModelPath, model.Bytes, model.Sha256, ReportBytes, cancellation);
            }
        }
        finally
        {
            IsDownloading = false;
        }
    }

    private async Task DownloadAndVerifyRuntimeAsync(CrispAsrRuntime runtime, Action<long> reportBytes, CancellationToken cancellation)
    {
        string targetDir = RuntimeFolder(runtime);
        string archivePath = targetDir + ".tar.gz.download";
        string stageDir = targetDir + ".staging";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(targetDir)!);
            await DownloadAndVerifyFileAsync(http, runtime.ArchiveUrl, archivePath, runtime.ArchiveBytes, runtime.ArchiveSha256, reportBytes, cancellation);
            if (Directory.Exists(stageDir)) Directory.Delete(stageDir, recursive: true);
            Directory.CreateDirectory(stageDir);
            ExtractAndVerifyBinaries(archivePath, stageDir, runtime.Binaries);
            if (Directory.Exists(targetDir)) Directory.Delete(targetDir, recursive: true);
            Directory.Move(stageDir, targetDir);
        }
        finally
        {
            TryDeleteFile(archivePath);
            if (Directory.Exists(stageDir))
            {
                try { Directory.Delete(stageDir, recursive: true); } catch { }
            }
        }
    }

    /// Streams a .tar.gz archive, extracting only exact whitelisted bin/&lt;dll&gt; entries
    /// (never trusting tar paths) and verifying every extracted DLL's byte length and SHA-256.
    internal static void ExtractAndVerifyBinaries(string tarGzPath, string destinationDir, IReadOnlyList<PinnedBinary> expected)
    {
        var byName = expected.ToDictionary(b => b.FileName, StringComparer.OrdinalIgnoreCase);
        var verified = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        using var file = File.OpenRead(tarGzPath);
        using var gzip = new GZipStream(file, CompressionMode.Decompress);
        using var reader = new TarReader(gzip);
        while (reader.GetNextEntry() is { } entry)
        {
            if (entry.EntryType is not (TarEntryType.RegularFile or TarEntryType.V7RegularFile)) continue;
            string normalized = entry.Name.Replace('\\', '/');
            if (normalized.Contains("..", StringComparison.Ordinal)) continue;
            // Only accept top-level <root>/bin/<dll> (skip duplicate ggml/bin copies).
            string[] parts = normalized.Split('/', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length != 3 || !string.Equals(parts[1], "bin", StringComparison.OrdinalIgnoreCase)) continue;
            string fileName = parts[2];
            if (!byName.TryGetValue(fileName, out var pinned)) continue;
            if (entry.DataStream is null) throw new InvalidDataException($"Missing payload for {fileName}");

            string outPath = Path.Combine(destinationDir, pinned.FileName);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            long written = 0;
            using (var output = File.Create(outPath))
            {
                byte[] buffer = new byte[64 * 1024];
                int read;
                while ((read = entry.DataStream.Read(buffer, 0, buffer.Length)) > 0)
                {
                    written += read;
                    if (written > pinned.Bytes) throw new InvalidDataException($"Oversized binary {fileName}");
                    hash.AppendData(buffer, 0, read);
                    output.Write(buffer, 0, read);
                }
            }
            string actualSha = Convert.ToHexString(hash.GetHashAndReset());
            if (written != pinned.Bytes || !string.Equals(actualSha, pinned.Sha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException($"Checksum mismatch for {fileName}");
            verified.Add(pinned.FileName);
        }

        if (verified.Count != expected.Count)
            throw new InvalidDataException($"Archive missing expected CrispASR binaries ({verified.Count}/{expected.Count})");
    }

    internal static async Task DownloadAndVerifyFileAsync(
        HttpClient client,
        string url,
        string destination,
        long expectedBytes,
        string expectedSha256,
        Action<long>? reportBytes,
        CancellationToken cancellation)
    {
        string staging = destination + ".download";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
            using var response = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, cancellation);
            response.EnsureSuccessStatusCode();
            await using var source = await response.Content.ReadAsStreamAsync(cancellation);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            long received = 0;
            await using (var file = File.Create(staging, 64 * 1024, FileOptions.Asynchronous))
            {
                byte[] buffer = new byte[64 * 1024];
                int count;
                while ((count = await source.ReadAsync(buffer, cancellation)) > 0)
                {
                    received += count;
                    if (received > expectedBytes) throw new InvalidDataException();
                    hash.AppendData(buffer, 0, count);
                    await file.WriteAsync(buffer.AsMemory(0, count), cancellation);
                    reportBytes?.Invoke(received);
                }
            }
            if (received != expectedBytes || !string.Equals(Convert.ToHexString(hash.GetHashAndReset()), expectedSha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException();
            File.Move(staging, destination, overwrite: true);
        }
        finally
        {
            TryDeleteFile(staging);
        }
    }

    public async Task PrewarmAsync(string language, CancellationToken cancellation)
    {
        if (!IsReady || Prewarmed) return;
        await gate.WaitAsync(cancellation);
        try
        {
            if (Prewarmed) return;
            EnsureSession();
            // Run a 0.5 s low-level synthetic sine pulse so Vulkan kernels compile at launch without
            // logging or retaining any audio, then discard the output.
            var pulse = new float[8_000];
            for (int i = 0; i < pulse.Length; i++) pulse[i] = 0.02f * MathF.Sin(2f * MathF.PI * 220f * i / 16_000f);
            session!.Transcribe(pulse, MapLanguage(language));
            Prewarmed = true;
        }
        finally { gate.Release(); }
    }

    public async Task<string> TranscribeAsync(byte[] audio, string language, IProgress<int>? progress, CancellationToken cancellation)
    {
        if (!IsReady) throw new VoiceError("ModelNeeded");
        float[] samples = Audio.WhisperSamples(audio);
        if (IsNearSilent(samples)) return "";

        await gate.WaitAsync(cancellation);
        try
        {
            cancellation.ThrowIfCancellationRequested();
            var active = EnsureSession();
            string raw = active.Transcribe(samples, MapLanguage(language));
            string stripped = TextCleanup.StripUnsupported(raw);
            return TextCleanup.IsSupported(stripped) ? TextCleanup.Finish(stripped) : "";
        }
        finally
        {
            gate.Release();
        }
    }

    private ICrispAsrSession EnsureSession()
    {
        if (session is not null) return session;
        var runtime = ResolveInstalledRuntime() ?? throw new VoiceError("ModelNeeded");
        int threads = Threads;

        if (runtime.SupportsGpu && !cpuOnly)
        {
            try
            {
                if (backend.TryOpen(runtime.Directory, ModelPath, threads, useGpu: true) is { } gpuSession)
                {
                    ActiveDevice = "Vulkan";
                    session = gpuSession;
                    return session;
                }
            }
            catch (Exception error) when (error is InvalidOperationException or DllNotFoundException)
            {
                // Fall through to CPU attempt below.
            }
        }

        if (backend.TryOpen(runtime.Directory, ModelPath, threads, useGpu: false) is { } cpuSession)
        {
            ActiveDevice = "CPU";
            session = cpuSession;
            return session;
        }

        throw new InvalidOperationException("Failed to initialize CrispASR Cohere session on Vulkan or CPU.");
    }

    private static int Threads => Math.Clamp(Environment.ProcessorCount / 2, 1, 8);

    private static void TryDeleteFile(string path)
    {
        try { File.Delete(path); } catch { }
    }

    public void Dispose()
    {
        session?.Dispose();
        session = null;
        gate.Dispose();
    }
}
