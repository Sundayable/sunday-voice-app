namespace SundayVoice;

internal static class Program
{
    internal const string Instance = @"Local\Sundayable.SundayVoice.Windows";

    [STAThread]
    private static void Main(string[] arguments)
    {
        using var mutex = new Mutex(true, Instance, out bool first);
        if (!first || arguments.Any(argument => argument.StartsWith("ca.sundayable.sunday-voice:", StringComparison.OrdinalIgnoreCase))) return;
        ApplicationConfiguration.Initialize();
        Theme.RegisterFonts();
        LocalSpeech.ConfigureRuntime();
        using var tray = new VoiceTray();
        Application.Run(tray);
    }
}
