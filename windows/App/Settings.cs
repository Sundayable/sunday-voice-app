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
