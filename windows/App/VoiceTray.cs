using System.ComponentModel;
using System.Net;
using System.Net.Http.Json;
using static SundayVoice.Strings;

namespace SundayVoice;

internal sealed class VoiceTray : ApplicationContext
{
    private readonly Settings settings = Settings.Load();
    private readonly HttpClient api = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        BaseAddress = new(Cloud.Origin), Timeout = TimeSpan.FromSeconds(65)
    };
    private readonly HttpClient downloads = new() { Timeout = TimeSpan.FromMinutes(3) };
    private readonly CancellationTokenSource closing = new();
    private readonly VoiceWindow window;
    private readonly NotifyIcon tray;
    private readonly Cloud cloud;
    private readonly LocalSpeech local;
    private readonly PushToTalkHooks? hooks;
    private readonly System.Windows.Forms.Timer duration = new() { Interval = Audio.MaxSeconds * 1000 };
    private CancellationTokenSource? signIn;
    private Account? account;
    private Microphone? microphone;
    private Native.Target target;
    private bool busy;
    private bool accountBusy;
    private bool finishInCloud;
    private string? lastText;

    internal VoiceTray()
    {
        bool firstLaunch = !File.Exists(Path.Combine(Settings.Folder, "settings.json"));
        cloud = new(api);
        local = new(downloads);
        window = new VoiceWindow(this, settings);
        _ = window.Handle;
        using var icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        var menu = new ContextMenuStrip();
        menu.Items.Add(Get("Open"), null, (_, _) => ShowWindow());
        menu.Items.Add(Get("CheckUpdates"), null, async (_, _) => await CheckUpdatesAsync());
        menu.Items.Add(Get("Quit"), null, (_, _) => ExitThread());
        tray = new NotifyIcon { Icon = icon is null ? SystemIcons.Application : (Icon)icon.Clone(), Text = Get("Title"), ContextMenuStrip = menu, Visible = true };
        tray.DoubleClick += (_, _) => ShowWindow();
        duration.Tick += (_, _) => StopRecording();
        try
        {
            hooks = new PushToTalkHooks { MouseButton = settings.MouseButton };
            hooks.Pressed += destination => window.BeginInvoke(() => StartRecording(destination));
            hooks.Released += () => window.BeginInvoke(StopRecording);
        }
        catch (Win32Exception) { Status("HookFailed", alert: true); }
        if (firstLaunch || !local.IsReady) ShowWindow();
        window.BeginInvoke(async () =>
        {
            if (firstLaunch)
            {
                Save();
                await DownloadAsync();
            }
            if (settings.PreferCloud && cloud.HasSession) await RefreshAsync();
        });
        UpdateMode();
    }

    internal bool InCloud => settings.PreferCloud && account?.CanDictate == true;

    private void ShowWindow()
    {
        window.Show();
        if (window.WindowState == FormWindowState.Minimized) window.WindowState = FormWindowState.Normal;
        window.Activate();
    }

    internal void SetMode(bool useCloud)
    {
        if (useCloud && account?.CanDictate != true)
        {
            Status(account?.Agreement.Required == true ? "ConsentNeeded" : "CloudNeeded");
            return;
        }
        settings.PreferCloud = useCloud;
        Save();
        UpdateMode();
        if (!useCloud && !local.IsReady && !local.IsDownloading) Status("ModelNeeded");
    }

    internal void SetMouse(int button)
    {
        settings.MouseButton = button;
        if (hooks is not null) hooks.MouseButton = button;
        Save();
    }

    internal void SetStats(bool value)
    {
        settings.ShareStats = value;
        Save();
    }

    internal void ResetStats()
    {
        settings.InstallId = Guid.NewGuid();
        Save();
        Status("ResetDone");
    }

    internal async Task DownloadAsync()
    {
        if (local.IsDownloading || local.IsReady) return;
        window.Model.Enabled = false;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
            timeout.CancelAfter(TimeSpan.FromMinutes(20));
            await local.DownloadAsync(new Progress<int>(percent =>
            {
                if (local.IsDownloading) window.Status.Text = Format("Downloading", percent);
            }), timeout.Token);
            Status("ModelReady");
        }
        catch (Exception error) when (error is HttpRequestException or IOException or OperationCanceledException or UnauthorizedAccessException)
        {
            Status("DownloadFailed", alert: true);
        }
        finally { UpdateMode(); }
    }

    internal async Task SignInAsync()
    {
        if (signIn is not null) { signIn.Cancel(); return; }
        if (accountBusy || busy) return;
        using var attempt = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        signIn = attempt;
        accountBusy = true;
        UpdateMode();
        Status("SignInBrowser");
        try
        {
            account = await cloud.SignInAsync(attempt.Token);
            settings.PreferCloud = account.CanDictate;
            Save();
            Status(account.CanDictate ? "Pro" : account.Agreement.Required ? "ConsentNeeded" : "CloudNeeded");
        }
        catch (OperationCanceledException) when (attempt.IsCancellationRequested) { Status("Ready"); }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception) { Status("SignInFailed", alert: true); }
        finally { signIn = null; accountBusy = false; UpdateMode(); }
    }

    internal async Task RefreshAsync()
    {
        if (accountBusy || busy || !cloud.HasSession) return;
        accountBusy = true;
        UpdateMode();
        try
        {
            account = await cloud.AccountAsync(closing.Token);
            Status(account.CanDictate ? (InCloud ? "Pro" : "Free") : account.Agreement.Required ? "ConsentNeeded" : "CloudNeeded");
        }
        catch (Exception error) when (IsRecoverable(error))
        {
            if (!cloud.HasSession) account = null;
            Status(error is VoiceError ? "SignInFailed" : "NetworkFailed", alert: true);
        }
        finally { accountBusy = false; UpdateMode(); }
    }

    internal async Task SignOutAsync()
    {
        if (accountBusy || busy) return;
        accountBusy = true;
        account = null;
        settings.PreferCloud = false;
        Save();
        UpdateMode();
        try { await cloud.SignOutAsync(closing.Token); }
        catch (Exception error) when (IsRecoverable(error)) { }
        finally { accountBusy = false; UpdateMode(); }
        Status(cloud.HasSession ? "SignInFailed" : "SignedOut");
    }

    internal async Task CheckoutAsync()
    {
        if (accountBusy || !cloud.HasSession || busy) return;
        accountBusy = true;
        UpdateMode();
        try { await cloud.OpenCheckoutAsync(closing.Token); Status("CheckoutOpened"); }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception) { Status("NetworkFailed", alert: true); }
        finally { accountBusy = false; UpdateMode(); }
    }

    internal async Task SubscribeAsync(string email)
    {
        try
        {
            await cloud.SubscribeAsync(email, Locale, closing.Token);
            window.ClearSubscriptionForm();
            Status("Subscribed");
        }
        catch (Exception error) when (IsRecoverable(error)) { Status("SubscribeFailed"); }
    }

    internal async Task CheckUpdatesAsync()
    {
        try
        {
            var feed = await api.GetFromJsonAsync<UpdateFeed>("/windows-beta.json", closing.Token);
            if (feed is null || !Version.TryParse(feed.Version, out var latest)) throw new VoiceError("NetworkFailed");
            if (latest <= Settings.Version) { Status("UpToDate", alert: true); return; }
            if (MessageBox.Show(Format("UpdateAvailable", latest), Get("Title"), MessageBoxButtons.YesNo) == DialogResult.Yes)
                Cloud.OpenBrowser(Cloud.Origin + (Korean ? "/ko/install" : "/install") + "#windows-beta");
        }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception) { Status("NetworkFailed", alert: true); }
    }

    private sealed record UpdateFeed(string Version);

    internal void CopyLast()
    {
        if (lastText is null) return;
        try { Clipboard.SetText(lastText); Status("Copied"); }
        catch (System.Runtime.InteropServices.ExternalException) { Status("CopyInstead", alert: true); }
    }

    private void StartRecording(Native.Target destination)
    {
        if (busy || closing.IsCancellationRequested) return;
        if (destination.Window == 0 || destination.Focus == 0 || Native.IsNativePassword(destination)) return;
        finishInCloud = InCloud && !accountBusy;
        if (!finishInCloud && !local.IsReady) { Status("ModelNeeded", alert: true); return; }
        var current = new Microphone();
        try { current.Start(); }
        catch (Exception error) when (error is NAudio.MmException or InvalidOperationException)
        {
            current.Dispose();
            Status("MicFailed", alert: true);
            return;
        }
        busy = true;
        target = destination;
        microphone = current;
        duration.Start();
        UpdateMode();
        Status("Recording");
        _ = FinishRecordingAsync(current);
    }

    private void StopRecording()
    {
        duration.Stop();
        if (microphone is not { } current) return;
        microphone = null;
        current.Stop();
    }

    private async Task FinishRecordingAsync(Microphone current)
    {
        bool usedCloud = finishInCloud;
        try
        {
            byte[] audio = await current.Completion;
            if (closing.IsCancellationRequested || audio.Length < Audio.MinBytes) { Status("Ready"); return; }
            Status("Working");
            string text;
            bool fellBack = false;
            if (usedCloud)
            {
                try { (text, _) = await cloud.TranscribeAsync(audio, closing.Token); }
                catch (ServiceError failure) when (failure.Status == HttpStatusCode.PaymentRequired)
                {
                    usedCloud = false;
                    settings.PreferCloud = false;
                    Save();
                    fellBack = true;
                    text = await RecognizeLocalAsync(audio);
                }
            }
            else text = await RecognizeLocalAsync(audio);
            if (string.IsNullOrWhiteSpace(text)) { Status("NoSpeech", alert: true); return; }
            if (closing.IsCancellationRequested) return;
            lastText = text;
            window.Copy.Enabled = true;
            bool pasted = await Paste.InsertAsync(target, text);
            Status(pasted ? fellBack ? "LocalFallback" : "Inserted" : "CopyInstead", alert: !pasted || fellBack);
            if (usedCloud) _ = ReportAsync(() => cloud.RecordUsageAsync(closing.Token));
            if (settings.ShareStats) _ = ReportAsync(() => cloud.RecordStatsAsync(settings.InstallId, usedCloud, closing.Token));
        }
        catch (OperationCanceledException) when (closing.IsCancellationRequested) { }
        catch (ServiceError failure)
        {
            Status(failure.Status switch
            {
                HttpStatusCode.TooManyRequests => "Quota",
                HttpStatusCode.PreconditionRequired => "ConsentNeeded",
                HttpStatusCode.Unauthorized => "SignInFailed",
                _ => "DictationFailed"
            }, alert: true);
        }
        catch (VoiceError error) { Status(error.Message, alert: true); }
        catch (NAudio.MmException) { Status("MicFailed", alert: true); }
        catch (Exception) { Status("DictationFailed", alert: true); }
        finally
        {
            if (microphone == current) microphone = null;
            duration.Stop();
            current.Dispose();
            busy = false;
            UpdateMode();
        }
    }

    private Task<string> RecognizeLocalAsync(byte[] audio) =>
        Task.Run(() => local.TranscribeAsync(audio, closing.Token), closing.Token);

    private void UpdateMode() => window.SetMode(InCloud, cloud.HasSession, account, accountBusy, signIn is not null,
        busy, !local.IsReady && !local.IsDownloading);

    private void Status(string key, bool alert = false)
    {
        if (closing.IsCancellationRequested) return;
        window.Status.Text = Get(key);
        if (alert && !window.Visible) tray.ShowBalloonTip(4000, Get("Title"), Get(key), ToolTipIcon.Info);
    }

    private void Save()
    {
        try { settings.Save(); }
        catch (IOException) { Status("DictationFailed", alert: true); }
    }

    private static async Task ReportAsync(Func<Task> report)
    {
        try { await report(); }
        catch (Exception error) when (IsRecoverable(error)) { }
    }

    private static bool IsRecoverable(Exception error) => error is VoiceError or ServiceError or HttpRequestException
        or IOException or OperationCanceledException or System.Text.Json.JsonException;

    protected override void ExitThreadCore()
    {
        closing.Cancel();
        hooks?.Dispose();
        StopRecording();
        tray.Visible = false;
        base.ExitThreadCore();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            duration.Dispose();
            hooks?.Dispose();
            tray.ContextMenuStrip?.Dispose();
            tray.Icon?.Dispose();
            tray.Dispose();
            window.Dispose();
            // The process exits after the message loop. A native decode may still be returning after cancellation.
            if (!busy) local.Dispose();
            downloads.Dispose();
            api.Dispose();
            closing.Dispose();
        }
        base.Dispose(disposing);
    }
}
