using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;

namespace SundayVoice;

internal interface ICrispAsrSession : IDisposable
{
    string BackendName { get; }
    string Transcribe(float[] pcm16k, string language);
}

internal interface ICrispAsrBackend
{
    bool HasVulkanLoader { get; }
    ICrispAsrSession? TryOpen(string libraryDirectory, string modelPath, int threads, bool useGpu);
}

/// Minimal C# P/Invoke binding for CrispASR v0.8.57 (crispasr.dll, MIT).
/// Loads crispasr.dll from an isolated directory using LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR so its
/// sibling ggml*.dll files never collide with Whisper.net's ggml-*-whisper.dll libraries.
internal static class CrispAsrNative
{
    internal const string LibraryName = "crispasr";
    internal const string CohereV2Backend = "cohere_v2";
    private const uint LoadLibrarySearchDllLoadDir = 0x00000100;
    private const uint LoadLibrarySearchDefaultDirs = 0x00001000;

    private static readonly object LoadGate = new();
    private static bool resolverInstalled;
    private static string? activeLibraryDirectory;
    private static nint loadedHandle;
    private static bool logSilenced;
    private static GgmlLogCallback? silentLogCallback;

    /// Exact ABI layout of crispasr_open_params_v1 (abi_version = 2, 48 bytes).
    [StructLayout(LayoutKind.Sequential)]
    internal struct OpenParamsV2
    {
        internal int AbiVersion;
        internal int Threads;
        internal int UseGpu;
        internal int Verbosity;
        internal int FlashAttn;
        internal int GpuLayers;
        internal int Reserved0;
        internal int Reserved1;
        internal int Reserved2;
        internal int Reserved3;
        internal int Reserved4;
        internal int Reserved5;

        internal static OpenParamsV2 Create(int threads, bool useGpu) => new()
        {
            AbiVersion = 2,
            Threads = Math.Max(1, threads),
            UseGpu = useGpu ? 1 : 0,
            Verbosity = 0,
            FlashAttn = 1,
            GpuLayers = -1,
        };
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void GgmlLogCallback(int level, nint text, nint userData);

    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern nint LoadLibraryExW(string fileName, nint file, uint flags);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void crispasr_set_gpu_backend([MarshalAs(UnmanagedType.LPUTF8Str)] string? name);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint crispasr_session_open_with_params(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string modelPath,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? backendName,
        ref OpenParamsV2 options);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint crispasr_session_backend(nint session);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint crispasr_session_transcribe_lang(
        nint session,
        float[] pcm,
        int sampleCount,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? language);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int crispasr_session_result_n_segments(nint result);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint crispasr_session_result_segment_text(nint result, int index);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void crispasr_session_result_free(nint result);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void crispasr_session_close(nint session);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void whisper_log_set(GgmlLogCallback? callback, nint userData);

    internal static bool HasVulkanLoader()
    {
        if (!NativeLibrary.TryLoad("vulkan-1.dll", out nint handle)) return false;
        NativeLibrary.Free(handle);
        return true;
    }

    internal static void EnsureLibraryLoaded(string libraryDirectory)
    {
        lock (LoadGate)
        {
            if (!resolverInstalled)
            {
                NativeLibrary.SetDllImportResolver(typeof(CrispAsrNative).Assembly, Resolve);
                resolverInstalled = true;
            }
            if (loadedHandle != 0)
            {
                if (!string.Equals(activeLibraryDirectory, libraryDirectory, StringComparison.OrdinalIgnoreCase))
                    return;
                return;
            }
            string fullPath = Path.Combine(libraryDirectory, "crispasr.dll");
            if (!File.Exists(fullPath)) throw new DllNotFoundException($"Missing {fullPath}");
            nint handle = LoadLibraryExW(fullPath, 0, LoadLibrarySearchDllLoadDir | LoadLibrarySearchDefaultDirs);
            if (handle == 0)
                throw new DllNotFoundException($"LoadLibraryExW failed for {fullPath} (Win32={Marshal.GetLastWin32Error()})");
            loadedHandle = handle;
            activeLibraryDirectory = libraryDirectory;
        }
        SilenceNativeLogs();
    }

    private static nint Resolve(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
    {
        if (!string.Equals(libraryName, LibraryName, StringComparison.Ordinal)) return 0;
        lock (LoadGate)
        {
            return loadedHandle;
        }
    }

    private static void SilenceNativeLogs()
    {
        lock (LoadGate)
        {
            if (logSilenced) return;
            silentLogCallback = (_, _, _) => { };
            try { whisper_log_set(silentLogCallback, 0); }
            catch (EntryPointNotFoundException) { }
            logSilenced = true;
        }
    }

    internal sealed class LiveBackend : ICrispAsrBackend
    {
        public bool HasVulkanLoader => CrispAsrNative.HasVulkanLoader();

        public ICrispAsrSession? TryOpen(string libraryDirectory, string modelPath, int threads, bool useGpu)
        {
            EnsureLibraryLoaded(libraryDirectory);
            // Leave GPU backend preference empty ("") when useGpu=true so ggml_backend_init_best()
            // prefers a discrete Vulkan GPU over an integrated GPU; pass "cpu" when useGpu=false.
            crispasr_set_gpu_backend(useGpu ? "" : "cpu");
            var options = OpenParamsV2.Create(threads, useGpu);
            nint handle = crispasr_session_open_with_params(modelPath, CohereV2Backend, ref options);
            if (handle == 0) return null;
            string backend = Marshal.PtrToStringUTF8(crispasr_session_backend(handle)) ?? CohereV2Backend;
            return new NativeSession(handle, backend);
        }
    }

    private sealed class NativeSession(nint handle, string backendName) : ICrispAsrSession
    {
        private nint session = handle;
        public string BackendName => backendName;

        public string Transcribe(float[] pcm16k, string language)
        {
            ObjectDisposedException.ThrowIf(session == 0, this);
            if (pcm16k.Length == 0) return "";
            nint result = crispasr_session_transcribe_lang(session, pcm16k, pcm16k.Length, language);
            if (result == 0) throw new InvalidOperationException("CrispASR transcription returned null result.");
            try
            {
                int count = crispasr_session_result_n_segments(result);
                if (count <= 0) return "";
                var sb = new StringBuilder();
                for (int i = 0; i < count; i++)
                {
                    nint ptr = crispasr_session_result_segment_text(result, i);
                    if (ptr == 0) continue;
                    string? text = Marshal.PtrToStringUTF8(ptr);
                    if (!string.IsNullOrEmpty(text)) sb.Append(text);
                }
                return sb.ToString();
            }
            finally
            {
                crispasr_session_result_free(result);
            }
        }

        public void Dispose()
        {
            nint s = Interlocked.Exchange(ref session, 0);
            if (s != 0) crispasr_session_close(s);
        }
    }
}
