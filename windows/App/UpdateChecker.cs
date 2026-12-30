using System.Security.Cryptography;
using System.Text.Json;

namespace SundayVoice;

internal sealed record UpdateManifest(
    string Version,
    string? Sha256,
    string DownloadUrl,
    string InstallPageUrl,
    string WhatsNewUrl,
    bool IsRecommended);

internal static class UpdateChecker
{
    internal static readonly TimeSpan CheckInterval = TimeSpan.FromHours(4);
    internal static readonly TimeSpan BalloonCooldown = TimeSpan.FromHours(24);

    internal static string BuildUserAgent(string version) => $"Sunday Voice/{version} (Windows)";

    internal static string InstallPageUrl(bool korean) =>
        Cloud.Origin + (korean ? "/ko/install#windows-beta" : "/install#windows-beta");

    internal static string DefaultDownloadUrl(string channel) =>
        Cloud.Origin + (string.Equals(channel, "beta", StringComparison.OrdinalIgnoreCase)
            ? "/download/windows?channel=beta"
            : "/download/windows");

    internal static string WhatsNewUrl(string version, bool korean)
    {
        string path = korean ? "/ko/updates" : "/updates";
        string clean = version.Trim().TrimStart('v', 'V');
        return string.IsNullOrEmpty(clean) ? Cloud.Origin + path : $"{Cloud.Origin}{path}#windows-v{clean}";
    }

    internal static UpdateManifest? ParseVersionApiResponse(
        string json,
        string channel,
        bool korean,
        Version currentVersion)
    {
        using var doc = JsonDocument.Parse(json);
        if (!doc.RootElement.TryGetProperty("windows", out var win) || win.ValueKind != JsonValueKind.Object)
            return null;

        string key = string.Equals(channel, "beta", StringComparison.OrdinalIgnoreCase) ? "beta" : "stable";
        if (!win.TryGetProperty(key, out var target) || target.ValueKind != JsonValueKind.Object)
            return null;

        string? verText = ReadString(target, "version");
        if (string.IsNullOrWhiteSpace(verText) || !Version.TryParse(verText, out var latest))
            return null;
        if (latest <= currentVersion)
            return null;

        string? sha256 = ReadString(target, "sha256");
        string downloadUrl = ReadHttpsUrl(target, "downloadUrl") ?? DefaultDownloadUrl(key);
        string installPageUrl = InstallPageUrl(korean);
        if (target.TryGetProperty("installPageUrl", out var pages) && pages.ValueKind == JsonValueKind.Object)
        {
            installPageUrl = ReadHttpsUrl(pages, korean ? "ko" : "en") ?? installPageUrl;
        }

        bool recommended = false;
        string? minRecommended = ReadString(win, "minRecommendedVersion");
        if (!string.IsNullOrWhiteSpace(minRecommended) && Version.TryParse(minRecommended, out var floor))
            recommended = currentVersion < floor;

        return new UpdateManifest(
            latest.ToString(3),
            string.IsNullOrWhiteSpace(sha256) ? null : sha256.Trim().ToLowerInvariant(),
            downloadUrl,
            installPageUrl,
            WhatsNewUrl(latest.ToString(3), korean),
            recommended);
    }

    internal static UpdateManifest? ParseLegacyFeedResponse(
        string json,
        string channel,
        bool korean,
        Version currentVersion)
    {
        using var doc = JsonDocument.Parse(json);
        string? verText = ReadString(doc.RootElement, "version");
        if (string.IsNullOrWhiteSpace(verText) || !Version.TryParse(verText, out var latest))
            return null;
        if (latest <= currentVersion)
            return null;

        string? sha256 = ReadString(doc.RootElement, "sha256");
        return new UpdateManifest(
            latest.ToString(3),
            string.IsNullOrWhiteSpace(sha256) ? null : sha256.Trim().ToLowerInvariant(),
            DefaultDownloadUrl(channel),
            InstallPageUrl(korean),
            WhatsNewUrl(latest.ToString(3), korean),
            false);
    }

    internal static bool ShouldShowBalloon(
        string? version,
        string? lastPromptedVersion,
        DateTimeOffset? lastPromptedAt,
        DateTimeOffset now)
    {
        if (string.IsNullOrWhiteSpace(version)) return false;
        if (!string.Equals(version, lastPromptedVersion, StringComparison.OrdinalIgnoreCase)) return true;
        if (lastPromptedAt is null) return true;
        return (now - lastPromptedAt.Value) >= BalloonCooldown;
    }

    internal static bool VerifySha256(string filePath, string? expectedHex)
    {
        if (string.IsNullOrWhiteSpace(expectedHex)) return true;
        string expected = expectedHex.Trim().ToLowerInvariant();
        if (expected.Length != 64) return false;
        using var stream = File.OpenRead(filePath);
        string actual = Convert.ToHexString(SHA256.HashData(stream)).ToLowerInvariant();
        return CryptographicOperations.FixedTimeEquals(
            System.Text.Encoding.ASCII.GetBytes(actual),
            System.Text.Encoding.ASCII.GetBytes(expected));
    }

    internal static bool IsSafeUpdateUrl(string? url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return false;
        if (uri.Scheme != Uri.UriSchemeHttps) return false;
        return uri.Host.Equals("voice.sundayable.com", StringComparison.OrdinalIgnoreCase)
            || uri.Host.Equals("github.com", StringComparison.OrdinalIgnoreCase)
            || uri.Host.EndsWith(".githubusercontent.com", StringComparison.OrdinalIgnoreCase);
    }

    private static string? ReadString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    private static string? ReadHttpsUrl(JsonElement obj, string name)
    {
        string? raw = ReadString(obj, name);
        return IsSafeUpdateUrl(raw) ? raw : null;
    }
}
