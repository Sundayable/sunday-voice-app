namespace SundayVoice;

internal static class Program
{
    internal const string Instance = @"Local\Sundayable.SundayVoice.Windows";

    [STAThread]
    private static void Main(string[] arguments)
    {
        string? pendingInstaller = null;
        using (var mutex = new Mutex(true, Instance, out bool first))
        {
            if (!first || arguments.Any(argument => argument.StartsWith("ca.sundayable.sunday-voice:", StringComparison.OrdinalIgnoreCase))) return;
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            AppDomain.CurrentDomain.UnhandledException += (_, _) => RecordCrashMarker();
            Application.ThreadException += (_, _) => RecordCrashMarker();
            ApplicationConfiguration.Initialize();
            Theme.RegisterFonts();
            LocalSpeech.ConfigureRuntime();
            using var tray = new VoiceTray();
            Application.Run(tray);
            pendingInstaller = tray.PendingInstallerPath;
        }
        if (!string.IsNullOrEmpty(pendingInstaller) && File.Exists(pendingInstaller))
        {
            try { Cloud.OpenBrowser(pendingInstaller); }
            catch { }
        }
    }

    /// Writes a content-free timestamp marker on crash so the next launch can report a coarse `crash` counter
    /// (only if anonymous diagnostics are enabled). Never writes stack traces, paths, or user text.
    private static void RecordCrashMarker()
    {
        try
        {
            Directory.CreateDirectory(Settings.Folder);
            File.WriteAllText(Settings.CrashMarkerFile, DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString());
        }
        catch { }
    }
}
