using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace SundayVoice;

internal sealed class VoiceError(string messageKey) : Exception(messageKey);
internal sealed class ServiceError(HttpStatusCode status) : Exception
{
    internal HttpStatusCode Status { get; } = status;
}

internal sealed record Account(
    [property: JsonPropertyName("user")] Account.User Identity,
    [property: JsonPropertyName("features")] Account.Features Entitlements,
    [property: JsonPropertyName("consent")] Account.Consent Agreement,
    [property: JsonPropertyName("plan")] string Plan)
{
    internal sealed record User([property: JsonPropertyName("email")] string Email);
    internal sealed record Features([property: JsonPropertyName("cloud")] bool Cloud);
    internal sealed record Consent([property: JsonPropertyName("required")] bool Required);
    internal bool CanDictate => Entitlements.Cloud && !Agreement.Required;
}

internal sealed class Cloud(HttpClient http)
{
    internal const string Origin = "https://voice.sundayable.com";
    private const string Redirect = "ca.sundayable.sunday-voice://auth";
    private readonly SemaphoreSlim refreshLock = new(1);
    private string? refresh = Settings.ReadRefreshToken();
    private Tokens? tokens;
    private DateTimeOffset expires;

    private sealed record Tokens(
        [property: JsonPropertyName("access_token")] string Access,
        [property: JsonPropertyName("refresh_token")] string Refresh,
        [property: JsonPropertyName("expires_in")] int Lifetime);

    internal bool HasSession => !string.IsNullOrEmpty(refresh);

    internal static void OpenBrowser(string url) => Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });

    internal async Task<Account> SignInAsync(CancellationToken cancellation)
    {
        string verifier = RandomState();
        string state = RandomState();
        string challenge = Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
        OpenBrowser($"{Origin}/auth/google/start?code_challenge={challenge}&state={state}&redirect_uri={Uri.EscapeDataString(Redirect)}");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromMinutes(10));
        while (true)
        {
            await Task.Delay(TimeSpan.FromSeconds(2), timeout.Token);
            var handoff = await PostAsync<JsonElement>("/api/auth/poll", new { state }, timeout.Token);
            if (handoff.TryGetProperty("pending", out var pending) && pending.ValueKind == JsonValueKind.True) continue;
            if (!handoff.TryGetProperty("state", out var actual) || actual.GetString() != state
                || !handoff.TryGetProperty("code", out var code) || code.ValueKind != JsonValueKind.String)
                throw new VoiceError("SignInFailed");
            var granted = await PostAsync<Tokens>("/api/auth/token", new
            {
                grant_type = "authorization_code", code = code.GetString(), code_verifier = verifier
            }, timeout.Token);
            await refreshLock.WaitAsync(timeout.Token);
            try { AcceptTokens(granted); }
            finally { refreshLock.Release(); }
            return await AccountAsync(timeout.Token);
        }
    }

    internal Task<Account> AccountAsync(CancellationToken cancellation) =>
        ReadAccountAsync(cancellation);

    private async Task<Account> ReadAccountAsync(CancellationToken cancellation)
    {
        using var response = await AuthenticatedAsync(() => new(HttpMethod.Get, "/api/me"), cancellation);
        return await ReadAsync<Account>(response, cancellation);
    }

    internal async Task SignOutAsync(CancellationToken cancellation)
    {
        await refreshLock.WaitAsync(cancellation);
        try
        {
            string? token = refresh;
            Settings.DeleteRefreshToken();
            refresh = null;
            tokens = null;
            if (token is not null)
                await PostAsync<JsonElement>("/api/auth/logout", new { refresh_token = token }, cancellation);
        }
        finally { refreshLock.Release(); }
    }

    internal Task OpenCheckoutAsync(CancellationToken cancellation) => OpenBillingAsync("/api/billing/checkout", cancellation);

    internal Task OpenPortalAsync(CancellationToken cancellation) => OpenBillingAsync("/api/billing/portal", cancellation);

    private async Task OpenBillingAsync(string path, CancellationToken cancellation)
    {
        using var response = await AuthenticatedAsync(() => JsonRequest(path, new { source = "web" }), cancellation);
        var payload = await ReadAsync<JsonElement>(response, cancellation);
        if (Uri.TryCreate(payload.GetProperty("url").GetString(), UriKind.Absolute, out var uri)
            && uri.Scheme == "https" && uri.Host is "checkout.stripe.com" or "billing.stripe.com")
            OpenBrowser(uri.AbsoluteUri);
        else throw new VoiceError("NetworkFailed");
    }

    internal async Task<(string Text, bool Cleaned)> TranscribeAsync(byte[] audio, bool english, CancellationToken cancellation)
    {
        string turn = Guid.NewGuid().ToString();
        byte[] pcm = Audio.CloudPcm(audio);
        using var transcription = await AuthenticatedAsync(() =>
        {
            var request = new HttpRequestMessage(HttpMethod.Post, "/api/stt/transcribe") { Content = new ByteArrayContent(pcm) };
            request.Content.Headers.ContentType = new("application/octet-stream");
            request.Headers.Add("X-Dictation-ID", turn);
            return request;
        }, cancellation);
        var result = await ReadAsync<JsonElement>(transcription, cancellation);
        string raw = result.GetProperty("text").GetString() ?? "";
        if (!TextCleanup.IsSupported(raw)) return ("", false);
        if (raw.Length > 4000) return (TextCleanup.Finish(raw), false);

        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        try
        {
            using var response = await AuthenticatedAsync(() =>
            {
                var request = JsonRequest("/api/rewrite", new { mode = english ? "english" : "bilingual", text = raw, tier = "primary", turn_id = turn, final = true });
                request.Headers.Add("X-Rewrite-Attempt", $"{turn}:primary");
                request.Headers.Add("X-Rewrite-Purpose", "final");
                return request;
            }, timeout.Token);
            CheckStatus(response);
            using var reader = new StreamReader(await response.Content.ReadAsStreamAsync(timeout.Token));
            string? cleaned = await ReadRewriteAsync(reader, timeout.Token);
            if (cleaned is not null) return (english ? TextCleanup.GuardEnglish(raw, cleaned) : TextCleanup.GuardRewrite(raw, cleaned), true);
        }
        catch (Exception error) when (!cancellation.IsCancellationRequested &&
            error is ServiceError or HttpRequestException or OperationCanceledException or IOException or JsonException)
        {
            // A successful recognition is still usable when cleanup is unavailable.
        }
        return (TextCleanup.Finish(raw), false);
    }

    internal static async Task<string?> ReadRewriteAsync(TextReader reader, CancellationToken cancellation)
    {
        var text = new StringBuilder();
        while (await reader.ReadLineAsync(cancellation) is { } line)
        {
            if (!line.StartsWith("data:", StringComparison.Ordinal)) continue;
            string data = line[5..].Trim();
            if (data == "[DONE]") return null;
            using var message = JsonDocument.Parse(data);
            if (!message.RootElement.TryGetProperty("choices", out var choices) || choices.GetArrayLength() == 0) continue;
            var choice = choices[0];
            if (choice.TryGetProperty("delta", out var delta) && delta.TryGetProperty("content", out var content)
                && content.ValueKind == JsonValueKind.String)
                text.Append(content.GetString());
            if (text.Length > 8000) return null;
            if (choice.TryGetProperty("finish_reason", out var finish) && finish.ValueKind == JsonValueKind.String)
                return finish.GetString() == "stop" && text.Length > 0 ? text.ToString() : null;
        }
        return null;
    }

    internal async Task RecordUsageAsync(CancellationToken cancellation)
    {
        using var response = await AuthenticatedAsync(() => JsonRequest("/api/usage", new { dictations = 1 }), cancellation);
        CheckStatus(response);
    }

    internal async Task RecordStatsAsync(
        Guid id,
        bool cloud,
        string channel = "stable",
        int? dictationCount = null,
        string? errorCode = null,
        string? onboardingStep = null,
        bool? firstLaunch = null,
        bool? firstDictation = null,
        string? latencyBucket = null,
        string? retentionPing = null,
        CancellationToken cancellation = default)
    {
        var body = new Dictionary<string, object>
        {
            ["install_id"] = id.ToString(),
            ["day"] = DateTime.UtcNow.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
            ["app_version"] = Settings.VersionText,
            ["platform"] = "windows",
            ["os_version"] = Settings.CoarseOsVersion(),
            ["channel"] = channel == "beta" ? "beta" : "stable",
            ["mode"] = cloud ? "pro" : "local",
        };
        if (dictationCount is > 0) body["dictation_count"] = dictationCount.Value;
        if (!string.IsNullOrEmpty(errorCode)) body["error_code"] = Settings.CoarseErrorCode(errorCode);
        if (!string.IsNullOrEmpty(onboardingStep)) body["onboarding_step"] = onboardingStep;
        if (firstLaunch == true) body["first_launch"] = true;
        if (firstDictation == true) body["first_dictation"] = true;
        if (!string.IsNullOrEmpty(latencyBucket)) body["latency_bucket"] = latencyBucket;
        if (!string.IsNullOrEmpty(retentionPing)) body["retention_ping"] = retentionPing;
        _ = await PostAsync<JsonElement>("/api/stats", body, cancellation);
    }

    internal async Task SubmitFeedbackAsync(
        Guid id,
        string category,
        string message,
        string? contactEmail,
        bool attachLogs,
        string? logs,
        Guid? installId,
        string channel,
        bool cloud,
        CancellationToken cancellation)
    {
        var body = new Dictionary<string, object>
        {
            ["id"] = id.ToString(),
            ["category"] = category == "feedback" ? "feedback" : "bug",
            ["message"] = message.Trim(),
            ["attach_logs"] = attachLogs,
            ["platform"] = "windows",
            ["app_version"] = Settings.VersionText,
            ["os_version"] = Settings.CoarseOsVersion(),
            ["channel"] = channel == "beta" ? "beta" : "stable",
            ["mode"] = cloud ? "pro" : "local",
        };
        if (!string.IsNullOrWhiteSpace(contactEmail)) body["contact_email"] = contactEmail.Trim();
        if (attachLogs && !string.IsNullOrWhiteSpace(logs)) body["logs"] = logs.Length > 32_000 ? logs[..32_000] : logs;
        if (installId is { } iid) body["install_id"] = iid.ToString();

        using var request = JsonRequest("/api/feedback", body);
        if (HasSession)
        {
            try
            {
                string bearer = await AccessAsync(null, cancellation);
                request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", bearer);
            }
            catch (Exception error) when (error is VoiceError or ServiceError or HttpRequestException or OperationCanceledException)
            {
                // Allow signed-out / expired-session users to still send feedback.
            }
        }
        using var response = await http.SendAsync(request, cancellation);
        CheckStatus(response);
    }

    internal async Task SubscribeAsync(string email, string locale, CancellationToken cancellation) =>
        _ = await PostAsync<JsonElement>("/api/updates/subscribe", new
        {
            email, locale, consent = true, source = "settings_account"
        }, cancellation);

    private async Task<HttpResponseMessage> AuthenticatedAsync(Func<HttpRequestMessage> build, CancellationToken cancellation)
    {
        string bearer = await AccessAsync(null, cancellation);
        using var request = build();
        var response = await SendAsync(request, bearer, cancellation);
        if (response.StatusCode != HttpStatusCode.Unauthorized) return response;
        response.Dispose();
        bearer = await AccessAsync(bearer, cancellation);
        using var retry = build();
        return await SendAsync(retry, bearer, cancellation);
    }

    private Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, string bearer, CancellationToken cancellation)
    {
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", bearer);
        request.Headers.Add("X-Sunday-Voice-Version", $"{Settings.VersionText} (Windows)");
        return http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellation);
    }

    private async Task<string> AccessAsync(string? rejected, CancellationToken cancellation)
    {
        await refreshLock.WaitAsync(cancellation);
        try
        {
            if (tokens is { } current && current.Access != rejected && DateTimeOffset.UtcNow < expires) return current.Access;
            string token = refresh ?? throw new VoiceError("SignInFailed");
            try
            {
                var next = await PostAsync<Tokens>("/api/auth/token", new { grant_type = "refresh_token", refresh_token = token }, cancellation);
                AcceptTokens(next);
                return next.Access;
            }
            catch (ServiceError failure) when (failure.Status is HttpStatusCode.BadRequest or HttpStatusCode.Unauthorized)
            {
                refresh = null;
                tokens = null;
                Settings.DeleteRefreshToken();
                throw new VoiceError("SignInFailed");
            }
        }
        finally { refreshLock.Release(); }
    }

    private void AcceptTokens(Tokens next)
    {
        if (string.IsNullOrEmpty(next.Access) || string.IsNullOrEmpty(next.Refresh)) throw new VoiceError("SignInFailed");
        refresh = next.Refresh;
        tokens = next;
        expires = DateTimeOffset.UtcNow.AddSeconds(next.Lifetime - 30);
        Settings.SaveRefreshToken(next.Refresh);
    }

    private static HttpRequestMessage JsonRequest(string path, object body) => new(HttpMethod.Post, path) { Content = JsonContent.Create(body) };

    private async Task<T> PostAsync<T>(string path, object body, CancellationToken cancellation)
    {
        using var response = await http.PostAsJsonAsync(path, body, cancellation);
        return await ReadAsync<T>(response, cancellation);
    }

    private static async Task<T> ReadAsync<T>(HttpResponseMessage response, CancellationToken cancellation)
    {
        CheckStatus(response);
        return await response.Content.ReadFromJsonAsync<T>(cancellation) ?? throw new VoiceError("NetworkFailed");
    }

    private static void CheckStatus(HttpResponseMessage response)
    {
        if (!response.IsSuccessStatusCode) throw new ServiceError(response.StatusCode);
    }

    private static string RandomState() => Base64Url(RandomNumberGenerator.GetBytes(32));
    private static string Base64Url(byte[] data) => Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');
}
