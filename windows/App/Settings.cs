using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace SundayVoice;

internal sealed class Settings
{
    internal static readonly string Folder = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Sundayable", "SundayVoice");
    private static readonly string SettingsFile = Path.Combine(Folder, "settings.json");
    private static readonly string TokenFile = Path.Combine(Folder, "refresh.dpapi");
    internal static readonly Version Version = typeof(Settings).Assembly.GetName().Version!;
    internal static string VersionText => Version.ToString(3);

    public bool ShareStats { get; set; }
    public bool PreferCloud { get; set; }
    public int MouseButton { get; set; }
    public Guid InstallId { get; set; } = Guid.NewGuid();
    public string? Dictate { get; set; }
    public string? DictateExtra { get; set; }
    public string? English { get; set; }
    public string? EnglishExtra { get; set; }
    public bool AutoEnterDictate { get; set; }
    public bool AutoEnterEnglish { get; set; }
    public bool KeepOnClipboard { get; set; }
    public string? Microphone { get; set; }
    public string Language { get; set; } = "system";
    public bool OnboardingDone { get; set; }
    public string? LastVersion { get; set; }

    internal Shortcut? Get(VoiceAction action, bool extra) => action switch
    {
        VoiceAction.Dictate when extra => DictateExtra is null && MouseButton is 1 or 2 ? new Shortcut(Mods.None, 0, MouseButton) : Shortcut.Parse(DictateExtra),
        VoiceAction.Dictate => Dictate == "" ? null : Shortcut.Parse(Dictate) ?? Shortcut.DefaultDictate,
        _ when extra => Shortcut.Parse(EnglishExtra),
        _ => English == "" ? null : Shortcut.Parse(English) ?? Shortcut.DefaultEnglish
    };

    /// Empty string = deliberately cleared (no fallback to the default).
    internal void Set(VoiceAction action, bool extra, Shortcut? value)
    {
        string text = value?.ToString() ?? "";
        if (action == VoiceAction.Dictate && extra) { DictateExtra = text; MouseButton = 0; }
        else if (action == VoiceAction.Dictate) Dictate = text;
        else if (extra) EnglishExtra = text;
        else English = text;
    }

    internal void RestoreDefaultShortcuts()
    {
        Dictate = English = null;
        DictateExtra = EnglishExtra = "";
        MouseButton = 0;
    }

    internal bool AutoEnter(VoiceAction action) => action == VoiceAction.Dictate ? AutoEnterDictate : AutoEnterEnglish;

    internal IEnumerable<(VoiceAction, Shortcut)> Bindings()
    {
        foreach (var action in new[] { VoiceAction.Dictate, VoiceAction.English })
            foreach (bool extra in new[] { false, true })
                if (Get(action, extra) is { } shortcut) yield return (action, shortcut);
    }

    internal static Settings Load()
    {
        try { return JsonSerializer.Deserialize<Settings>(File.ReadAllText(SettingsFile)) ?? new(); }
        catch (Exception error) when (error is IOException or JsonException) { return new(); }
    }

    internal void Save() => WriteAtomic(SettingsFile, JsonSerializer.SerializeToUtf8Bytes(this));

    internal static string? ReadRefreshToken()
    {
        try
        {
            var bytes = ProtectedData.Unprotect(File.ReadAllBytes(TokenFile), null, DataProtectionScope.CurrentUser);
            try { return Encoding.UTF8.GetString(bytes); }
            finally { CryptographicOperations.ZeroMemory(bytes); }
        }
        catch (Exception error) when (error is IOException or CryptographicException) { return null; }
    }

    internal static void SaveRefreshToken(string token)
    {
        var bytes = Encoding.UTF8.GetBytes(token);
        try { WriteAtomic(TokenFile, ProtectedData.Protect(bytes, null, DataProtectionScope.CurrentUser)); }
        finally { CryptographicOperations.ZeroMemory(bytes); }
    }

    internal static void DeleteRefreshToken() => File.Delete(TokenFile);

    private static void WriteAtomic(string path, byte[] data)
    {
        Directory.CreateDirectory(Folder);
        string temp = path + ".tmp";
        try
        {
            File.WriteAllBytes(temp, data);
            File.Move(temp, path, overwrite: true);
        }
        finally { File.Delete(temp); }
    }
}
