using System.Globalization;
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
    internal static readonly string CrashMarkerFile = Path.Combine(Folder, "crash-pending.txt");
    internal static readonly string BreadcrumbsFile = Path.Combine(Folder, "breadcrumbs.jsonl");
    internal static readonly Version Version = typeof(Settings).Assembly.GetName().Version!;
    internal static string VersionText => Version.ToString(3);

    /// Default ON for new installs and updates (with one-time non-blocking notice); opt-out anytime in Settings → General.
    public bool ShareStats { get; set; } = true;
    public bool DiagnosticsNoticeShown { get; set; }
    public bool DiagnosticsExplicitChoice { get; set; }
    public string? FirstSeenDay { get; set; }
    public bool FirstLaunchSent { get; set; }
    public bool FirstDictationSent { get; set; }
    public bool RetentionD1Sent { get; set; }
    public bool RetentionD7Sent { get; set; }
    /// Release update channel: "stable" (default) or "beta".
    public string UpdateChannel { get; set; } = "stable";
    /// Local speech engine: "whisper" (default/fallback) or "cohere_beta" (opt-in Cohere Transcribe 2 Nano).
    public string LocalEngine { get; set; } = "whisper";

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

    internal string NormalizedChannel => string.Equals(UpdateChannel, "beta", StringComparison.OrdinalIgnoreCase) ? "beta" : "stable";
    internal bool UseCohereBeta => string.Equals(LocalEngine, "cohere_beta", StringComparison.OrdinalIgnoreCase);

    /// Enables default-ON anonymous diagnostics once on new installs and upgrades (unless the user already made an explicit choice).
    /// Returns true once when a one-time non-blocking notice should be displayed.
    internal bool ApplyDefaultOnMigrationIfNeeded()
    {
        if (DiagnosticsNoticeShown) return false;
        if (!DiagnosticsExplicitChoice) ShareStats = true;
        DiagnosticsNoticeShown = true;
        return ShareStats;
    }

    internal void SetShareStatsByUser(bool value)
    {
        DiagnosticsExplicitChoice = true;
        DiagnosticsNoticeShown = true;
        ShareStats = value;
    }

    internal static string CoarseOsVersion() =>
        Environment.OSVersion.Version.Build >= 22000 ? "Windows 11" : "Windows 10";

    internal static string? LatencyBucket(double? ms)
    {
        if (ms is not { } value || !double.IsFinite(value) || value < 0) return null;
        if (value < 500) return "lt_500ms";
        if (value < 1_000) return "500ms_1s";
        if (value < 2_000) return "1s_2s";
        if (value < 5_000) return "2s_5s";
        if (value < 10_000) return "5s_10s";
        return "gt_10s";
    }

    internal static string CoarseErrorCode(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "unknown";
        string code = raw.Trim().ToLowerInvariant();
        if (code.Contains("model_download") || code.Contains("download_failed")) return "model_download_failed";
        if (code.Contains("local_model")) return "local_model_missing";
        if (code.Contains("402") || code.Contains("payment_required")) return "http_402";
        if (code.Contains("403") || code.Contains("forbidden")) return "http_403";
        if (code.Contains("500") || code.Contains("502") || code.Contains("503") || code.Contains("504") || code.Contains("5xx")) return "http_5xx";
        if (code.Contains("crash")) return "crash";
        if (code.Contains("hang")) return "hang";
        if (code.Contains("hook")) return "hook_failed";
        if (code.Contains("mic")) return "mic_denied";
        if (code.Contains("permission")) return "permission_denied";
        if (code.Contains("no_speech")) return "no_speech";
        if (code.Contains("too_short")) return "too_short";
        if (code.Contains("paste")) return "paste_failed";
        if (code.Contains("quota")) return "quota_exceeded";
        if (code.Contains("subscription")) return "subscription_required";
        if (code.Contains("secure_field")) return "secure_field";
        if (code.Contains("cohere_fallback")) return "cohere_fallback";
        if (code.Contains("update_check")) return "update_check_failed";
        if (code.Contains("network") || code.Contains("timeout") || code.Contains("connection")) return "network";
        if (code.Contains("client_error")) return "client_error";
        return "unknown";
    }

    internal static string UtcDay(DateTimeOffset? now = null) =>
        (now ?? DateTimeOffset.UtcNow).UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

    internal static IReadOnlyList<string> DueRetentionPings(Settings s, DateTimeOffset? now = null)
    {
        var today = (now ?? DateTimeOffset.UtcNow).UtcDateTime.Date;
        string todayStr = today.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
        if (string.IsNullOrEmpty(s.FirstSeenDay) ||
            !DateTime.TryParseExact(s.FirstSeenDay, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var first))
        {
            s.FirstSeenDay = todayStr;
            return [];
        }
        int elapsed = (int)(today - first.Date).TotalDays;
        var due = new List<string>(2);
        if (elapsed >= 1 && !s.RetentionD1Sent) { s.RetentionD1Sent = true; due.Add("d1"); }
        if (elapsed >= 7 && !s.RetentionD7Sent) { s.RetentionD7Sent = true; due.Add("d7"); }
        return due;
    }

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
