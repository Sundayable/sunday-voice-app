using System.ComponentModel;
using System.Diagnostics;
using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.Win32;
using static SundayVoice.Strings;

namespace SundayVoice;

internal sealed class VoiceTray : ApplicationContext
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValue = "SundayVoice";
    private static readonly HashSet<string> ChatApps = new(StringComparer.OrdinalIgnoreCase)
    {
        "KakaoTalk", "slack", "Telegram", "Discord", "WhatsApp", "WhatsApp.Root", "ms-teams", "Teams", "ChatGPT", "Claude", "Signal", "LINE"
    };

    private readonly HttpClient api = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        BaseAddress = new(Cloud.Origin), Timeout = TimeSpan.FromSeconds(65)
    };
    private readonly HttpClient downloads = new() { Timeout = Timeout.InfiniteTimeSpan };
    private readonly CancellationTokenSource closing = new();
    private readonly Control invoker = new();
    private readonly NotifyIcon tray;
    private readonly Overlay overlay = new();
    private readonly Cloud cloud;
    private readonly LocalSpeech local;
    private readonly LocalSpeech turbo;
    private readonly CohereLocalSpeech cohere;
    private volatile bool cohereDisabledForSession;
    private readonly System.Windows.Forms.Timer duration = new() { Interval = Audio.MaxSeconds * 1000 };
    private readonly System.Windows.Forms.Timer retentionTimer = new() { Interval = 6 * 3600 * 1000 };
    private readonly System.Windows.Forms.Timer updateCheckTimer = new() { Interval = (int)UpdateChecker.CheckInterval.TotalMilliseconds };
    private readonly System.Threading.Timer hangWatchdog;
    private readonly List<string> breadcrumbs = [];
    private readonly HashSet<string> recordedSteps = [];
    private readonly HangWatchdogTracker hangTracker = new(NowSeconds());
    private LocalStreamingSession? streaming;
    private CancellationTokenSource? dictationCancel;
    private SettingsWindow? settingsWindow;
    private Onboarding? onboarding;
    private FeedbackDialog? feedbackDialog;
    private CancellationTokenSource? signIn;
    private UpdateManifest? availableUpdate;
    private string? lastBalloonVersion;
    private DateTimeOffset? lastBalloonAt;
    private bool updateBalloonActive;
    private Microphone? microphone;
    private Native.Target target;
    private VoiceAction currentAction;
    private bool busy;
    private bool accountBusy;
    private bool finishInCloud;

    internal Settings Settings { get; } = Settings.Load();
    internal ShortcutHooks? Hooks { get; }
    internal Account? Account { get; private set; }
    internal string? LastText { get; private set; }
    internal int? ModelPercent { get; private set; }
    internal string? AvailableUpdateVersion => availableUpdate?.Version;
    internal string? AvailableUpdateWhatsNewUrl => availableUpdate?.WhatsNewUrl;
    internal bool UpdateDownloading { get; private set; }
    internal int? UpdateDownloadPercent { get; private set; }
    internal string? PendingInstallerPath { get; private set; }
    internal event Action? Changed;
    internal event Action<int?>? ModelProgress;
    internal event Action<int?>? UpdateProgress;
    internal event Action<string, bool>? Notice;
    internal event Action? Tested;

    internal VoiceTray()
    {
        bool firstLaunch = !File.Exists(Path.Combine(Settings.Folder, "settings.json"));
        SetLanguage(Settings.Language);
        invoker.CreateControl();
        _ = invoker.Handle;
        api.DefaultRequestHeaders.UserAgent.TryParseAdd(UpdateChecker.BuildUserAgent(Settings.VersionText));
        downloads.DefaultRequestHeaders.UserAgent.TryParseAdd(UpdateChecker.BuildUserAgent(Settings.VersionText));
        cloud = new(api);
        local = new(downloads);
        turbo = new(downloads, LocalModel.Turbo);
        cohere = new(downloads);
        using var icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        tray = new NotifyIcon { Icon = icon is null ? SystemIcons.Application : (Icon)icon.Clone(), Text = "Sunday Voice", Visible = true };
        tray.ContextMenuStrip = new ContextMenuStrip { Renderer = new BrandRenderer(), ShowImageMargin = false, Font = Theme.Body(10f) };
        tray.ContextMenuStrip.Opening += (_, e) => { BuildMenu(); e.Cancel = false; };
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) OpenSettings(); };
        tray.BalloonTipClicked += (_, _) =>
        {
            if (!updateBalloonActive) return;
            updateBalloonActive = false;
            OpenSettings(0);
        };
        tray.BalloonTipClosed += (_, _) => updateBalloonActive = false;
        UpdateTooltip();
        duration.Tick += (_, _) => StopRecording();
        try
        {
            Hooks = new ShortcutHooks { Allowed = Allowed };
            Hooks.Pressed += (action, destination) => invoker.BeginInvoke(() => StartRecording(action, destination));
            Hooks.Released += _ => invoker.BeginInvoke(StopRecording);
            Hooks.Cancelled += _ => invoker.BeginInvoke(CancelRecording);
            ApplyShortcuts(save: false);
        }
        catch (Win32Exception)
        {
            Notify("HookFailed", alert: true);
            RecordDiagnosticError("hook_failed");
        }
        if (firstLaunch)
        {
            OpenAtLogin = true;
            Save();
        }
        bool showDiagNotice = Settings.ApplyDefaultOnMigrationIfNeeded();
        // First launch after an install or update: show what the keys and mouse button are.
        bool updated = Settings.LastVersion != Settings.VersionText;
        Settings.LastVersion = Settings.VersionText;
        if (updated || showDiagNotice) Save();
        LoadBreadcrumbs();
        AppendBreadcrumb("app_launch", null);
        CheckPendingCrashMarker();
        retentionTimer.Tick += (_, _) => RecordRetentionIfNeeded();
        retentionTimer.Start();
        updateCheckTimer.Tick += (_, _) => _ = CheckUpdatesSilentlyAsync();
        updateCheckTimer.Start();
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        hangWatchdog = new System.Threading.Timer(_ => CheckUiResponsiveness(), null, TimeSpan.FromSeconds(5), TimeSpan.FromSeconds(5));
        Prewarm();
        invoker.BeginInvoke(async () =>
        {
            RecordFirstLaunchIfNeeded();
            RecordRetentionIfNeeded();
            if (!Settings.OnboardingDone) OpenOnboarding();
            else
            {
                if (updated) OpenSettings(0);
                if (showDiagNotice) tray.ShowBalloonTip(7000, "Sunday Voice", Get("hud.diagnosticsNotice"), ToolTipIcon.Info);
            }
            if (cloud.HasSession) await RefreshAsync();
            _ = Task.Run(async () =>
            {
                try { await Task.Delay(TimeSpan.FromSeconds(5), closing.Token); }
                catch (OperationCanceledException) { return; }
                if (!closing.IsCancellationRequested && !invoker.IsDisposed && invoker.IsHandleCreated)
                    invoker.BeginInvoke(() => _ = CheckUpdatesSilentlyAsync());
            });
        });
    }

    internal bool SignedIn => cloud.HasSession;
    internal bool IsPro => Account?.CanDictate == true;
    internal bool InCloud => Settings.PreferCloud && IsPro;
    internal bool SigningIn => signIn is not null;
    internal bool AccountBusy => accountBusy;
    internal bool ModelReady => local.IsReady || CohereActive;
    internal bool WhisperBaseReady => local.IsReady;
    internal int? TurboPercent { get; private set; }
    internal bool TurboDownloading => turbo.IsDownloading;
    /// Larger Whisper model, offered only once a discrete GPU has been found.
    internal bool TurboOffered => LocalSpeech.DiscreteGpu is not null && !turbo.IsReady;

    internal bool CohereReady => cohere.IsReady;
    internal bool CohereDownloading => cohere.IsDownloading;
    internal int? CoherePercent { get; private set; }
    internal int CohereDownloadMb => cohere.DownloadSizeMb;
    internal bool CohereEnabled => Settings.UseCohereBeta;
    internal bool CohereActive => Settings.UseCohereBeta && cohere.IsReady && !cohereDisabledForSession;

    /// Default Whisper engine: large-v3-turbo on a discrete GPU, otherwise base.
    private ILocalTranscriber WhisperEngine => turbo.IsReady && (!LocalSpeech.GpuProbed || LocalSpeech.DiscreteGpu is not null) ? turbo : local;
    /// Active local engine: opt-in Beta Cohere Transcribe 2 Nano when ready & enabled, otherwise Whisper.
    private ILocalTranscriber Engine => CohereActive ? cohere : WhisperEngine;
    internal string EngineName => Engine.EngineName;
    internal bool ModelDownloading => local.IsDownloading;

    private bool Allowed(VoiceAction action) => action == VoiceAction.Dictate || (IsPro && !accountBusy);

    internal void ApplyShortcuts(bool save = true)
    {
        if (Hooks is not null) Hooks.Bindings = [.. Settings.Bindings()];
        if (save) Save();
        UpdateTooltip();
    }

    /// Tray tooltip: "Sunday Voice · Ctrl + Win 길게 누르기 · 마우스 옆 버튼 (뒤로, X1)" (Windows limit 127 characters).
    private void UpdateTooltip()
    {
        if (tray is null) return;
        var parts = new List<string> { "Sunday Voice" };
        if (Settings.Get(VoiceAction.Dictate, false) is { Mouse: 0 } key) parts.Add(Cards.Hold(key));
        if (Cards.MouseFor(Settings) is { } mouse) parts.Add(mouse.Display);
        string text = string.Join(" · ", parts);
        tray.Text = text.Length > 127 ? text[..127] : text;
    }

    internal void SetAutoEnter(VoiceAction action, bool value)
    {
        if (action == VoiceAction.Dictate) Settings.AutoEnterDictate = value; else Settings.AutoEnterEnglish = value;
        Save();
    }

    internal void KeyTested() => Tested?.Invoke();

    internal bool OpenAtLogin
    {
        get
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            return key?.GetValue(RunValue) is string;
        }
        set
        {
            try
            {
                using var key = Registry.CurrentUser.CreateSubKey(RunKey);
                if (value) key.SetValue(RunValue, $"\"{Application.ExecutablePath}\" --startup");
                else key.DeleteValue(RunValue, throwOnMissingValue: false);
            }
            catch (Exception error) when (error is UnauthorizedAccessException or IOException or System.Security.SecurityException) { }
        }
    }

    internal void SetKeepOnClipboard(bool value) { Settings.KeepOnClipboard = value; Save(); }
    internal void SetMicrophone(string? name) { Settings.Microphone = name; Save(); }

    internal int MicrophoneIndex()
    {
        if (Settings.Microphone is not { } name) return -1;
        return Array.IndexOf(Microphone.DeviceNames(), name);
    }

    internal void ChangeLanguage(string preference)
    {
        Settings.Language = preference;
        Save();
        SetLanguage(preference);
        tray.ContextMenuStrip!.Font = Theme.Body(10f);
        bool settingsOpen = settingsWindow is { IsDisposed: false, Visible: true };
        bool onboardingOpen = onboarding is { IsDisposed: false, Visible: true };
        var pane = settingsWindow?.Pane ?? 0;
        int step = onboarding?.StepIndex ?? 0;
        settingsWindow?.Dispose();
        settingsWindow = null;
        onboarding?.Dispose();
        onboarding = null;
        if (settingsOpen) OpenSettings(pane);
        if (onboardingOpen) OpenOnboarding(step);
    }

    internal void OpenSettings(int pane = 0)
    {
        if (settingsWindow is null || settingsWindow.IsDisposed)
        {
            settingsWindow = new SettingsWindow(this, pane);
        }
        else settingsWindow.Pane = pane;
        Present(settingsWindow);
    }

    internal void OpenOnboarding(int step = 0)
    {
        if (onboarding is null || onboarding.IsDisposed) onboarding = new Onboarding(this, step);
        Present(onboarding);
    }

    private static void Present(Form form)
    {
        form.Show();
        if (form.WindowState == FormWindowState.Minimized) form.WindowState = FormWindowState.Normal;
        form.Activate();
    }

    internal void FinishOnboarding()
    {
        Settings.OnboardingDone = true;
        Save();
        onboarding?.Close();
    }

    internal void SetMode(bool useCloud)
    {
        if (useCloud && !IsPro)
        {
            Notify(Account?.Agreement.Required == true ? "ConsentNeeded" : "CloudNeeded");
            return;
        }
        Settings.PreferCloud = useCloud;
        Save();
        Changed?.Invoke();
        if (!useCloud && !ModelReady && !local.IsDownloading) _ = DownloadAsync();
    }

    internal string PrewarmLanguage => LocalSpeech.PrewarmLanguage(Settings.Language);

    private void Prewarm()
    {
        var engine = Engine;
        if (!engine.IsReady || engine.Prewarmed) return;
        string language = PrewarmLanguage;
        _ = Task.Run(async () =>
        {
            try { await engine.PrewarmAsync(language, closing.Token); }
            catch (Exception error) when (ReferenceEquals(engine, cohere) && IsCohereNativeFailure(error))
            {
                cohereDisabledForSession = true;
                RecordDiagnosticError("cohere_fallback");
            }
            catch (Exception error) when (error is not OutOfMemoryException) { }
            // The first load probes the GPU (or detects Cohere runtime backend); refresh Settings.
            invoker.BeginInvoke(() => { Changed?.Invoke(); if (!ReferenceEquals(Engine, engine)) Prewarm(); });
        });
    }

    internal void SetLocalEngine(bool useCohereBeta)
    {
        Settings.LocalEngine = useCohereBeta ? "cohere_beta" : "whisper";
        if (useCohereBeta) cohereDisabledForSession = false;
        Save();
        Changed?.Invoke();
        Prewarm();
    }

    internal async Task DownloadCohereAsync()
    {
        if (cohere.IsDownloading || cohere.IsReady) return;
        CoherePercent = 0;
        Changed?.Invoke();
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
            timeout.CancelAfter(TimeSpan.FromMinutes(60));
            await cohere.DownloadAsync(new Progress<int>(percent =>
            {
                if (!cohere.IsDownloading) return;
                CoherePercent = percent;
                ModelProgress?.Invoke(percent);
            }), timeout.Token);
            CoherePercent = null;
            cohereDisabledForSession = false;
            Settings.LocalEngine = "cohere_beta";
            Save();
            Notify("model.cohere.ready");
            Prewarm();
        }
        catch (Exception error) when (error is HttpRequestException or IOException or OperationCanceledException or UnauthorizedAccessException or InvalidDataException)
        {
            CoherePercent = -1;
            Notify("ob.localModel.failed", alert: true);
            RecordDiagnosticError("model_download_failed");
        }
        finally { Changed?.Invoke(); }
    }

    private static bool IsCohereNativeFailure(Exception error) =>
        error is DllNotFoundException or BadImageFormatException or EntryPointNotFoundException or InvalidOperationException;

    internal async Task DownloadTurboAsync()
    {
        if (turbo.IsDownloading || turbo.IsReady) return;
        TurboPercent = 0;
        Changed?.Invoke();
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
            timeout.CancelAfter(TimeSpan.FromMinutes(60));
            await turbo.DownloadAsync(new Progress<int>(percent =>
            {
                if (!turbo.IsDownloading) return;
                TurboPercent = percent;
                ModelProgress?.Invoke(percent);
            }), timeout.Token);
            TurboPercent = null;
            Prewarm();
        }
        catch (Exception error) when (error is HttpRequestException or IOException or OperationCanceledException or UnauthorizedAccessException or InvalidDataException)
        {
            TurboPercent = -1;
            Notify("ob.localModel.failed", alert: true);
            RecordDiagnosticError("model_download_failed");
        }
        finally { Changed?.Invoke(); }
    }

    internal void SetStats(bool value)
    {
        Settings.SetShareStatsByUser(value);
        Save();
        if (value)
        {
            RecordFirstLaunchIfNeeded();
            RecordRetentionIfNeeded();
        }
    }

    internal void SetUpdateChannel(bool beta)
    {
        Settings.UpdateChannel = beta ? "beta" : "stable";
        Save();
        Changed?.Invoke();
        _ = CheckUpdatesSilentlyAsync();
    }

    internal void OpenFeedback()
    {
        if (feedbackDialog is null || feedbackDialog.IsDisposed) feedbackDialog = new FeedbackDialog(this);
        Present(feedbackDialog);
    }

    internal async Task<bool> SubmitFeedbackAsync(Guid id, string category, string message, string? contactEmail, bool attachLogs)
    {
        try
        {
            string? logs = attachLogs ? string.Join("\n", breadcrumbs) : null;
            Guid? installId = Settings.ShareStats ? Settings.InstallId : null;
            await cloud.SubmitFeedbackAsync(id, category, message, contactEmail, attachLogs, logs, installId, Settings.NormalizedChannel, InCloud, closing.Token);
            return true;
        }
        catch (Exception error) when (IsRecoverable(error)) { return false; }
    }

    internal void RecordOnboardingStep(string step)
    {
        if (!recordedSteps.Add(step)) return;
        AppendBreadcrumb("onboarding_step", step);
        if (!Settings.ShareStats) return;
        EnsureFirstSeenDay();
        _ = ReportAsync(() => cloud.RecordStatsAsync(
            Settings.InstallId, InCloud, Settings.NormalizedChannel, onboardingStep: step, cancellation: closing.Token));
    }

    internal void RecordDiagnosticError(string rawCode)
    {
        string coarse = Settings.CoarseErrorCode(rawCode);
        AppendBreadcrumb("error", coarse);
        if (!Settings.ShareStats) return;
        EnsureFirstSeenDay();
        _ = ReportAsync(() => cloud.RecordStatsAsync(
            Settings.InstallId, InCloud, Settings.NormalizedChannel, errorCode: coarse, cancellation: closing.Token));
    }

    private void RecordFirstLaunchIfNeeded()
    {
        if (!Settings.ShareStats || Settings.FirstLaunchSent) return;
        EnsureFirstSeenDay();
        Settings.FirstLaunchSent = true;
        Save();
        _ = ReportAsync(() => cloud.RecordStatsAsync(
            Settings.InstallId, InCloud, Settings.NormalizedChannel, firstLaunch: true, cancellation: closing.Token));
    }

    private void RecordRetentionIfNeeded()
    {
        if (!Settings.ShareStats) return;
        var due = Settings.DueRetentionPings(Settings);
        if (due.Count == 0) { if (Settings.FirstSeenDay is not null) Save(); return; }
        Save();
        foreach (string ping in due)
        {
            string p = ping;
            _ = ReportAsync(() => cloud.RecordStatsAsync(
                Settings.InstallId, InCloud, Settings.NormalizedChannel, retentionPing: p, cancellation: closing.Token));
        }
    }

    private void EnsureFirstSeenDay()
    {
        if (!string.IsNullOrEmpty(Settings.FirstSeenDay)) return;
        Settings.FirstSeenDay = Settings.UtcDay();
        Save();
    }

    private void CheckPendingCrashMarker()
    {
        try
        {
            if (!File.Exists(Settings.CrashMarkerFile)) return;
            File.Delete(Settings.CrashMarkerFile);
            RecordDiagnosticError("crash");
        }
        catch { }
    }

    private static double NowSeconds() => Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;

    private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode == PowerModes.Suspend) hangTracker.OnSuspend(NowSeconds());
        else if (e.Mode == PowerModes.Resume) hangTracker.OnResume(NowSeconds());
    }

    private void CheckUiResponsiveness()
    {
        if (closing.IsCancellationRequested || invoker.IsDisposed || !invoker.IsHandleCreated) return;
        if (hangTracker.ShouldReportHang(NowSeconds()))
        {
            RecordDiagnosticError("hang");
        }
        try
        {
            invoker.BeginInvoke(() => hangTracker.RecordPong(NowSeconds()));
        }
        catch { }
    }

    private void LoadBreadcrumbs()
    {
        try
        {
            if (!File.Exists(Settings.BreadcrumbsFile)) return;
            long cutoff = DateTimeOffset.UtcNow.AddDays(-7).ToUnixTimeSeconds();
            foreach (string line in File.ReadLines(Settings.BreadcrumbsFile).TakeLast(150))
            {
                if (line.Length > 0 && line.Length < 1024) breadcrumbs.Add(line);
            }
            if (breadcrumbs.Count > 150) breadcrumbs.RemoveRange(0, breadcrumbs.Count - 150);
            _ = cutoff;
        }
        catch { }
    }

    private void AppendBreadcrumb(string name, string? code)
    {
        try
        {
            string line = JsonSerializer.Serialize(new
            {
                at = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                name,
                code,
                app_version = Settings.VersionText,
                os_version = Settings.CoarseOsVersion(),
                channel = Settings.NormalizedChannel,
            });
            breadcrumbs.Add(line);
            if (breadcrumbs.Count > 150) breadcrumbs.RemoveAt(0);
            Directory.CreateDirectory(Settings.Folder);
            File.WriteAllLines(Settings.BreadcrumbsFile, breadcrumbs);
        }
        catch { }
    }

    internal void ResetStats()
    {
        Settings.InstallId = Guid.NewGuid();
        Save();
    }

    internal async Task DownloadAsync()
    {
        if (local.IsDownloading || local.IsReady) return;
        ModelPercent = 0;
        ModelProgress?.Invoke(0);
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
            timeout.CancelAfter(TimeSpan.FromMinutes(20));
            await local.DownloadAsync(new Progress<int>(percent =>
            {
                if (!local.IsDownloading) return;
                ModelPercent = percent;
                ModelProgress?.Invoke(percent);
            }), timeout.Token);
            ModelPercent = null;
            ModelProgress?.Invoke(null);
            Notify("ModelReady");
            Prewarm();
        }
        catch (Exception error) when (error is HttpRequestException or IOException or OperationCanceledException or UnauthorizedAccessException)
        {
            ModelPercent = -1;
            ModelProgress?.Invoke(-1);
            Notify("DownloadFailed", alert: true);
            RecordDiagnosticError("model_download_failed");
        }
        finally { Changed?.Invoke(); }
    }

    internal async Task SignInAsync()
    {
        if (signIn is not null) { signIn.Cancel(); return; }
        if (accountBusy || busy) return;
        using var attempt = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        signIn = attempt;
        accountBusy = true;
        Changed?.Invoke();
        try
        {
            Account = await cloud.SignInAsync(attempt.Token);
            Settings.PreferCloud = Account.CanDictate;
            Save();
            if (!Account.CanDictate) Notify(Account.Agreement.Required ? "ConsentNeeded" : "CloudNeeded");
        }
        catch (OperationCanceledException) when (attempt.IsCancellationRequested) { }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception) { Notify("SignInFailed", alert: true); }
        finally { signIn = null; accountBusy = false; Changed?.Invoke(); }
    }

    internal async Task RefreshAsync()
    {
        if (accountBusy || busy || !cloud.HasSession) return;
        accountBusy = true;
        Changed?.Invoke();
        try { Account = await cloud.AccountAsync(closing.Token); }
        catch (Exception error) when (IsRecoverable(error))
        {
            if (!cloud.HasSession) Account = null;
            Notify(error is VoiceError ? "SignInFailed" : "NetworkFailed", alert: true);
        }
        finally { accountBusy = false; Changed?.Invoke(); }
    }

    internal async Task SignOutAsync()
    {
        if (accountBusy || busy) return;
        accountBusy = true;
        Account = null;
        Settings.PreferCloud = false;
        Save();
        Changed?.Invoke();
        try { await cloud.SignOutAsync(closing.Token); }
        catch (Exception error) when (IsRecoverable(error)) { }
        finally { accountBusy = false; Changed?.Invoke(); }
        Notify(cloud.HasSession ? "SignInFailed" : "SignedOut");
    }

    /// Upgrade buttons: sign in first when needed, then open Stripe checkout.
    internal async Task UpgradeAsync()
    {
        if (!cloud.HasSession) await SignInAsync();
        if (cloud.HasSession && !IsPro) await BillingAsync(portal: false);
    }

    internal async Task BillingAsync(bool portal)
    {
        if (accountBusy || !cloud.HasSession || busy) return;
        accountBusy = true;
        Changed?.Invoke();
        try
        {
            if (portal) await cloud.OpenPortalAsync(closing.Token); else await cloud.OpenCheckoutAsync(closing.Token);
            Notify("CheckoutOpened");
        }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception) { Notify("NetworkFailed", alert: true); }
        finally { accountBusy = false; Changed?.Invoke(); }
    }

    internal async Task<bool> SubscribeAsync(string email)
    {
        try { await cloud.SubscribeAsync(email, Locale, closing.Token); return true; }
        catch (Exception error) when (IsRecoverable(error)) { return false; }
    }

    /// Checks `/api/version` (with fallback to the legacy JSON feed) without blocking dictation or popping modals.
    internal async Task<UpdateManifest?> CheckUpdatesSilentlyAsync()
    {
        if (closing.IsCancellationRequested || busy || UpdateDownloading) return availableUpdate;
        try
        {
            var found = await FetchUpdateManifestAsync(closing.Token);
            bool changed = !Equals(availableUpdate?.Version, found?.Version);
            availableUpdate = found;
            if (changed) Changed?.Invoke();
            if (found is not null && Settings.OnboardingDone && !busy)
            {
                bool settingsOpen = settingsWindow is { IsDisposed: false, Visible: true };
                var now = DateTimeOffset.UtcNow;
                if (!settingsOpen && UpdateChecker.ShouldShowBalloon(found.Version, lastBalloonVersion, lastBalloonAt, now))
                {
                    lastBalloonVersion = found.Version;
                    lastBalloonAt = now;
                    updateBalloonActive = true;
                    tray.ShowBalloonTip(
                        7000,
                        Format("update.balloon.title", found.Version),
                        Get("update.balloon.body"),
                        ToolTipIcon.Info);
                }
            }
            return found;
        }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception)
        {
            return availableUpdate;
        }
    }

    private async Task<UpdateManifest?> FetchUpdateManifestAsync(CancellationToken cancellation)
    {
        string channel = Settings.NormalizedChannel;
        try
        {
            using var resp = await api.GetAsync("/api/version", cancellation);
            if (resp.IsSuccessStatusCode)
            {
                string json = await resp.Content.ReadAsStringAsync(cancellation);
                return UpdateChecker.ParseVersionApiResponse(json, channel, Korean, Settings.Version);
            }
        }
        catch (Exception error) when (IsRecoverable(error))
        {
            // Fall through to legacy static manifest.
        }

        string feedPath = channel == "beta" ? "/windows-beta-channel.json" : "/windows-beta.json";
        using var legacyResp = await api.GetAsync(feedPath, cancellation);
        if (!legacyResp.IsSuccessStatusCode) throw new ServiceError(legacyResp.StatusCode);
        string legacyJson = await legacyResp.Content.ReadAsStringAsync(cancellation);
        return UpdateChecker.ParseLegacyFeedResponse(legacyJson, channel, Korean, Settings.Version);
    }

    /// One-click update: downloads and SHA-256 verifies the official installer, then hands off cleanly on exit.
    /// Falls back to the official install page in the browser if downloading fails. Never interrupts dictation.
    internal async Task StartUpdateAsync()
    {
        if (busy || UpdateDownloading || closing.IsCancellationRequested) return;
        var manifest = availableUpdate ?? await CheckUpdatesSilentlyAsync();
        if (manifest is null) return;
        if (!UpdateChecker.IsSafeUpdateUrl(manifest.DownloadUrl))
        {
            Cloud.OpenBrowser(manifest.InstallPageUrl);
            return;
        }

        UpdateDownloading = true;
        UpdateDownloadPercent = 0;
        Changed?.Invoke();
        UpdateProgress?.Invoke(0);

        string tempDir = Path.Combine(Path.GetTempPath(), "SundayVoice-Update");
        string fileName = $"SundayVoice-Windows-{manifest.Version}-x64-Setup.exe";
        string tempFile = Path.Combine(tempDir, fileName + ".part");
        string finalFile = Path.Combine(tempDir, fileName);
        try
        {
            Directory.CreateDirectory(tempDir);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
            timeout.CancelAfter(TimeSpan.FromMinutes(15));
            using var response = await downloads.GetAsync(manifest.DownloadUrl, HttpCompletionOption.ResponseHeadersRead, timeout.Token);
            if (!response.IsSuccessStatusCode) throw new ServiceError(response.StatusCode);
            long? totalBytes = response.Content.Headers.ContentLength;
            await using (var source = await response.Content.ReadAsStreamAsync(timeout.Token))
            await using (var destination = new FileStream(tempFile, FileMode.Create, FileAccess.Write, FileShare.None, 81920, useAsync: true))
            {
                byte[] buffer = new byte[81920];
                long downloaded = 0;
                int lastPercent = 0;
                int read;
                while ((read = await source.ReadAsync(buffer, timeout.Token)) > 0)
                {
                    await destination.WriteAsync(buffer.AsMemory(0, read), timeout.Token);
                    downloaded += read;
                    if (totalBytes is > 0)
                    {
                        int pct = (int)Math.Clamp(downloaded * 100 / totalBytes.Value, 0, 99);
                        if (pct != lastPercent)
                        {
                            lastPercent = pct;
                            UpdateDownloadPercent = pct;
                            UpdateProgress?.Invoke(pct);
                        }
                    }
                }
            }
            if (!UpdateChecker.VerifySha256(tempFile, manifest.Sha256))
            {
                throw new InvalidDataException("Installer SHA-256 verification failed.");
            }
            File.Move(tempFile, finalFile, overwrite: true);
            UpdateDownloadPercent = 100;
            UpdateProgress?.Invoke(100);
            if (busy || closing.IsCancellationRequested)
            {
                UpdateDownloading = false;
                Changed?.Invoke();
                return;
            }
            PendingInstallerPath = finalFile;
            ExitThread();
        }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception or UnauthorizedAccessException or InvalidDataException)
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
            UpdateDownloading = false;
            UpdateDownloadPercent = null;
            UpdateProgress?.Invoke(null);
            Changed?.Invoke();
            RecordDiagnosticError("update_check_failed");
            Cloud.OpenBrowser(manifest.InstallPageUrl);
        }
    }

    /// Returns the message to show. Offers one-click update when a newer build exists on the active channel.
    internal async Task<string> CheckUpdatesAsync(IWin32Window? owner = null)
    {
        try
        {
            var found = await FetchUpdateManifestAsync(closing.Token);
            availableUpdate = found;
            Changed?.Invoke();
            if (found is null) return Get("UpToDate");
            var page = new TaskDialogPage
            {
                Caption = "Sunday Voice",
                Text = Format("UpdateAvailable", found.Version),
                Buttons = { TaskDialogButton.Yes, TaskDialogButton.No }
            };
            var answer = owner is null ? TaskDialog.ShowDialog(page) : TaskDialog.ShowDialog(owner, page);
            if (answer == TaskDialogButton.Yes) _ = StartUpdateAsync();
            return Format("UpdateAvailable", found.Version);
        }
        catch (Exception error) when (IsRecoverable(error) || error is Win32Exception)
        {
            RecordDiagnosticError("update_check_failed");
            return Get("NetworkFailed");
        }
    }

    internal void CopyLast()
    {
        if (LastText is null) return;
        try { Clipboard.SetText(LastText); overlay.Show(PillState.Copied); }
        catch (System.Runtime.InteropServices.ExternalException) { Notify("CopyInstead", alert: true); }
    }

    // Dictation -----------------------------------------------------------------------------

    private void StartRecording(VoiceAction action, Native.Target destination)
    {
        if (busy || closing.IsCancellationRequested) return;
        if (destination.Window == 0) return;
        if (Native.IsNativePassword(destination)) { overlay.Show(PillState.Error, Get("error.password")); RecordDiagnosticError("secure_field"); return; }
        bool english = action == VoiceAction.English;
        finishInCloud = english || (InCloud && !accountBusy);
        if (!finishInCloud && !ModelReady)
        {
            overlay.Show(PillState.Error, Get("dictation.localModelMissing"));
            RecordDiagnosticError("local_model_missing");
            if (!local.IsDownloading) _ = DownloadAsync();
            return;
        }
        var current = new Microphone(MicrophoneIndex(), finishInCloud ? Audio.MaxSeconds : Audio.LocalMaxSeconds);
        current.Level += overlay.SetLevel;
        var cancel = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        streaming = finishInCloud ? null : new LocalStreamingSession(Engine, LocalSpeech.ResolveActionLanguage(action), cancel.Token);
        if (streaming is { } session) current.Data += session.Append;
        try { current.Start(); }
        catch (Exception error) when (error is NAudio.MmException or InvalidOperationException)
        {
            cancel.Dispose();
            streaming = null;
            current.Dispose();
            overlay.Show(PillState.Error, Get("MicFailed"));
            RecordDiagnosticError("mic_denied");
            return;
        }
        busy = true;
        currentAction = action;
        target = destination;
        microphone = current;
        dictationCancel = cancel;
        duration.Interval = (finishInCloud ? Audio.MaxSeconds : Audio.LocalMaxSeconds) * 1000;
        duration.Start();
        overlay.Show(PillState.Listening, action: action);
        Changed?.Invoke();
        _ = FinishRecordingAsync(current, action, cancel);
    }

    private void StopRecording()
    {
        duration.Stop();
        if (microphone is not { } current) return;
        microphone = null;
        current.Stop();
    }

    private void CancelRecording()
    {
        if (microphone is not { } current) return;
        current.Level -= overlay.SetLevel;
        cancelled = current;
        dictationCancel?.Cancel();
        StopRecording();
        overlay.Show(PillState.Hidden);
    }

    private Microphone? cancelled;

    private async Task FinishRecordingAsync(Microphone current, VoiceAction action, CancellationTokenSource cancel)
    {
        bool usedCloud = finishInCloud;
        var session = streaming;
        bool english = action == VoiceAction.English;
        try
        {
            byte[] audio = await current.Completion;
            current.Level -= overlay.SetLevel;
            if (session is not null) current.Data -= session.Append;
            if (closing.IsCancellationRequested || cancelled == current) return;
            if (audio.Length < Audio.MinBytes) { overlay.Show(PillState.Error, Get("error.tooShort")); RecordDiagnosticError("too_short"); return; }
            var latencyWatch = Stopwatch.StartNew();
            overlay.Show(PillState.Processing, action: action);
            string text;
            if (usedCloud)
            {
                try { (text, _) = await cloud.TranscribeAsync(audio, english, closing.Token); }
                catch (ServiceError failure) when (failure.Status == HttpStatusCode.PaymentRequired && ModelReady)
                {
                    RecordDiagnosticError("http_402");
                    usedCloud = false;
                    Settings.PreferCloud = false;
                    Save();
                    text = await RecognizeLocalAsync(audio, null, action);
                    Notify("LocalFallback", alert: true);
                }
            }
            else text = await RecognizeLocalAsync(audio, session, action);
            if (string.IsNullOrWhiteSpace(text)) { overlay.Show(PillState.Error, Get("error.noSpeech")); RecordDiagnosticError("no_speech"); return; }
            if (closing.IsCancellationRequested) return;
            LastText = text;
            bool pasted = await Paste.InsertAsync(target, text, restore: !Settings.KeepOnClipboard);
            latencyWatch.Stop();
            if (pasted)
            {
                if (Settings.AutoEnter(action) && ChatApps.Contains(Native.ProcessName(target.Window) ?? ""))
                {
                    await Task.Delay(80);
                    if (Native.SameWindow(target, Native.Foreground())) Native.EnterKeystroke();
                }
                overlay.Show(PillState.Done);
            }
            else
            {
                RecordDiagnosticError("paste_failed");
                try { Clipboard.SetText(text); overlay.Show(PillState.Pending); }
                catch (System.Runtime.InteropServices.ExternalException) { overlay.Show(PillState.Error, Get("CopyInstead")); }
            }
            if (usedCloud) _ = ReportAsync(() => cloud.RecordUsageAsync(closing.Token));
            if (Settings.ShareStats)
            {
                EnsureFirstSeenDay();
                bool isFirst = !Settings.FirstDictationSent;
                if (isFirst) { Settings.FirstDictationSent = true; Save(); }
                string? bucket = Settings.LatencyBucket(latencyWatch.Elapsed.TotalMilliseconds);
                _ = ReportAsync(() => cloud.RecordStatsAsync(
                    Settings.InstallId,
                    usedCloud,
                    Settings.NormalizedChannel,
                    dictationCount: 1,
                    firstDictation: isFirst ? true : null,
                    latencyBucket: bucket,
                    cancellation: closing.Token));
            }
        }
        catch (OperationCanceledException) when (closing.IsCancellationRequested || cancel.IsCancellationRequested) { }
        catch (ServiceError failure)
        {
            string errCode = (int)failure.Status switch
            {
                402 => "http_402",
                403 => "http_403",
                429 => "quota_exceeded",
                >= 500 => "http_5xx",
                _ => "network"
            };
            RecordDiagnosticError(errCode);
            overlay.Show(PillState.Error, Get(failure.Status switch
            {
                HttpStatusCode.TooManyRequests => "Quota",
                HttpStatusCode.PreconditionRequired => "ConsentNeeded",
                HttpStatusCode.Unauthorized => "SignInFailed",
                HttpStatusCode.PaymentRequired => "error.subscriptionRequired",
                _ => "DictationFailed"
            }));
        }
        catch (VoiceError error) { RecordDiagnosticError(error.Message); overlay.Show(PillState.Error, Get(error.Message)); }
        catch (NAudio.MmException) { RecordDiagnosticError("mic_denied"); overlay.Show(PillState.Error, Get("MicFailed")); }
        catch (HttpRequestException) { RecordDiagnosticError("network"); overlay.Show(PillState.Error, Get("error.connectionLost")); }
        catch (Exception) { RecordDiagnosticError("unknown"); overlay.Show(PillState.Error, Get("DictationFailed")); }
        finally
        {
            if (microphone == current) microphone = null;
            if (streaming == session) streaming = null;
            if (cancelled == current) cancelled = null;
            if (dictationCancel == cancel) dictationCancel = null;
            duration.Stop();
            current.Dispose();
            cancel.Dispose();
            busy = false;
            Changed?.Invoke();
        }
    }

    /// Streaming result when every chunk succeeded, otherwise one decode of the full audio.
    /// If opt-in Cohere Beta hits a native failure, transparently disables it for this session and
    /// falls back to the default Whisper engine on the same audio so no dictation is lost.
    private async Task<string> RecognizeLocalAsync(byte[] audio, LocalStreamingSession? session, VoiceAction action)
    {
        var progress = new Progress<int>(overlay.SetProgress);
        if (session is not null && await Task.Run(() => session.FinishAsync(progress), closing.Token) is { } streamed)
            return TextCleanup.Finish(streamed);
        var engine = Engine;
        string language = LocalSpeech.ResolveActionLanguage(action);
        try
        {
            return await Task.Run(() => engine.TranscribeAsync(audio, language, progress, closing.Token), closing.Token);
        }
        catch (Exception error) when (ReferenceEquals(engine, cohere) && IsCohereNativeFailure(error))
        {
            cohereDisabledForSession = true;
            RecordDiagnosticError("cohere_fallback");
            Notify("model.cohere.fallback", alert: true);
            invoker.BeginInvoke(() => Changed?.Invoke());
            var fallback = WhisperEngine;
            if (!fallback.IsReady) throw;
            return await Task.Run(() => fallback.TranscribeAsync(audio, language, progress, closing.Token), closing.Token);
        }
    }

    // Tray menu -----------------------------------------------------------------------------

    private void BuildMenu()
    {
        var menu = tray.ContextMenuStrip!;
        foreach (ToolStripItem old in menu.Items.Cast<ToolStripItem>().ToList()) old.Dispose();
        menu.Items.Clear();
        menu.Font = Theme.Body(10f);
        string state = busy ? Get(currentAction == VoiceAction.English ? "menu.listening.translate" : "menu.listening.bilingual") : Get("menu.ready");
        menu.Items.Add(new ToolStripLabel("Sunday Voice") { Font = Theme.Display(12f), Margin = new Padding(8, 8, 8, 0) });
        menu.Items.Add(new ToolStripLabel(Korean ? state : state.ToUpperInvariant()) { Font = Theme.Label(7.8f), ForeColor = Theme.Muted, Margin = new Padding(8, 0, 8, 0) });
        menu.Items.Add(new ToolStripLabel(Account?.Identity.Email ?? Get(InCloud ? "mode.status.proCloud" : "mode.status.freeLocal")) { ForeColor = Theme.Muted, Margin = new Padding(8, 0, 8, 6) });
        menu.Items.Add(new ToolStripSeparator());
        if (AvailableUpdateVersion is { } updateVersion)
        {
            var updateItem = menu.Items.Add(
                UpdateDownloading
                    ? Format("update.banner.downloading", Math.Max(0, UpdateDownloadPercent ?? 0))
                    : Format("menu.updateAvailable", updateVersion),
                null,
                async (_, _) => await StartUpdateAsync());
            updateItem.Enabled = !UpdateDownloading && !busy;
            menu.Items.Add(new ToolStripSeparator());
        }
        foreach (var (label, value, pane) in Cards.SummaryRows(this))
        {
            var row = menu.Items.Add($"{label}:  {value}", null, (_, _) => OpenSettings(pane));
            row.ToolTipText = Get("keys.change");
        }
        menu.Items.Add(new ToolStripSeparator());
        if (IsPro) menu.Items.Add(Get(InCloud ? "mode.switch.toLocal" : "mode.switch.toProCloud"), null, (_, _) => SetMode(!InCloud));
        else menu.Items.Add(Get("mode.status.freeLocalUpgrade"), null, async (_, _) => await UpgradeAsync());
        if (!InCloud && !ModelReady && !local.IsDownloading) menu.Items.Add(Get("menu.downloadLocalModel"), null, async (_, _) => await DownloadAsync());
        menu.Items.Add(new ToolStripSeparator());
        var copy = menu.Items.Add(Get("menu.recent.copyLatest"), null, (_, _) => CopyLast());
        copy.Enabled = LastText is not null;
        menu.Items.Add(Get("menu.settings"), null, (_, _) => OpenSettings());
        menu.Items.Add(Get("menu.setup"), null, (_, _) => OpenOnboarding());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(Get("menu.updates"), null, async (_, _) =>
        {
            string result = await CheckUpdatesAsync();
            if (result == Get("UpToDate") || result == Get("NetworkFailed")) tray.ShowBalloonTip(4000, "Sunday Voice", result, ToolTipIcon.Info);
        });
        menu.Items.Add(Get("menu.feedback"), null, (_, _) => OpenFeedback());
        if (SignedIn) menu.Items.Add(Get("menu.signOut"), null, async (_, _) => await SignOutAsync());
        else menu.Items.Add(Get("menu.upgradePro"), null, async (_, _) => await UpgradeAsync());
        menu.Items.Add(Format("menu.quit", "Sunday Voice"), null, (_, _) => ExitThread());
        foreach (ToolStripItem item in menu.Items)
            if (item is ToolStripMenuItem) { item.Padding = new Padding(4, 5, 4, 5); item.ForeColor = Theme.Text; }
    }

    // Plumbing ------------------------------------------------------------------------------

    private void Notify(string key, bool alert = false)
    {
        if (closing.IsCancellationRequested) return;
        bool shown = settingsWindow is { Visible: true } || onboarding is { Visible: true };
        Notice?.Invoke(Get(key), alert);
        if (alert && !shown) tray.ShowBalloonTip(4000, "Sunday Voice", Get(key), ToolTipIcon.Info);
    }

    private void Save()
    {
        try { Settings.Save(); }
        catch (IOException) { Notify("DictationFailed", alert: true); }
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
        Paste.CancelPendingRestore();
        Hooks?.Dispose();
        StopRecording();
        tray.Visible = false;
        base.ExitThreadCore();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            SystemEvents.PowerModeChanged -= OnPowerModeChanged;
            hangWatchdog.Dispose();
            updateCheckTimer.Dispose();
            retentionTimer.Dispose();
            duration.Dispose();
            Hooks?.Dispose();
            tray.ContextMenuStrip?.Dispose();
            tray.Icon?.Dispose();
            tray.Dispose();
            settingsWindow?.Dispose();
            onboarding?.Dispose();
            feedbackDialog?.Dispose();
            overlay.Dispose();
            invoker.Dispose();
            // The process exits after the message loop. A native decode may still be returning after cancellation.
            if (!busy) { local.Dispose(); turbo.Dispose(); cohere.Dispose(); }
            downloads.Dispose();
            api.Dispose();
            closing.Dispose();
        }
        base.Dispose(disposing);
    }
}

/// Tracks main-thread responsiveness while suppressing false-positive hangs across Windows sleep/Modern Standby.
internal sealed class HangWatchdogTracker
{
    internal const double HangThresholdSeconds = 9.0;
    internal const double SuspendGapSeconds = 15.0;

    private readonly object gate = new();
    private double lastPongSeconds;
    private double lastTickSeconds;
    private bool isSleeping;
    private bool reported;

    internal HangWatchdogTracker(double initialSeconds)
    {
        lastPongSeconds = initialSeconds;
        lastTickSeconds = initialSeconds;
    }

    internal void RecordPong(double nowSeconds)
    {
        lock (gate)
        {
            lastPongSeconds = nowSeconds;
        }
    }

    internal void OnSuspend(double nowSeconds)
    {
        lock (gate)
        {
            isSleeping = true;
            lastPongSeconds = nowSeconds;
            lastTickSeconds = nowSeconds;
        }
    }

    internal void OnResume(double nowSeconds)
    {
        lock (gate)
        {
            isSleeping = false;
            lastPongSeconds = nowSeconds;
            lastTickSeconds = nowSeconds;
        }
    }

    internal bool ShouldReportHang(double nowSeconds)
    {
        lock (gate)
        {
            double tickGap = nowSeconds - lastTickSeconds;
            lastTickSeconds = nowSeconds;
            if (isSleeping)
            {
                lastPongSeconds = nowSeconds;
                return false;
            }
            if (tickGap > SuspendGapSeconds)
            {
                lastPongSeconds = nowSeconds;
                return false;
            }
            if (!reported && (nowSeconds - lastPongSeconds) > HangThresholdSeconds)
            {
                reported = true;
                return true;
            }
            return false;
        }
    }
}

/// Brand colours for the tray menu.
internal sealed class BrandRenderer() : ToolStripProfessionalRenderer(new BrandColors())
{
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
    {
        if (!e.Item.Selected || !e.Item.Enabled) return;
        var g = e.Graphics;
        Theme.Smooth(g);
        using var path = Theme.Round(new RectangleF(4, 1, e.Item.Width - 8, e.Item.Height - 2), 6);
        using var brush = new SolidBrush(Theme.Dark ? Theme.Alpha(Theme.PaperColor, 0.10) : Theme.SurfaceColor);
        g.FillPath(brush, path);
    }

    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
    {
        e.TextColor = e.Item.Enabled ? e.Item.ForeColor : Theme.Alpha(Theme.Text, 0.4);
        base.OnRenderItemText(e);
    }

    private sealed class BrandColors : ProfessionalColorTable
    {
        public override Color ToolStripDropDownBackground => Theme.Panel;
        public override Color MenuBorder => Theme.Rule;
        public override Color SeparatorDark => Theme.Rule;
        public override Color SeparatorLight => Theme.Panel;
        public override Color ImageMarginGradientBegin => Theme.Panel;
        public override Color ImageMarginGradientMiddle => Theme.Panel;
        public override Color ImageMarginGradientEnd => Theme.Panel;
        public override Color MenuItemSelected => Theme.SurfaceColor;
        public override Color MenuItemBorder => Color.Transparent;
    }
}
