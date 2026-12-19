import AppKit
import Foundation
import MetricKit
import DictationEngine

extension Prefs {
    /// Anonymous diagnostics toggle. Default ON for new installs and updates (with one-time non-blocking notice);
    /// users can turn it off anytime in Settings → General. Never sends audio, transcripts, typed text,
    /// contacts, emails, or window contents.
    static var anonymousStatsEnabled: Bool {
        get {
            if let value = UserDefaults.standard.object(forKey: "anonymousStatsEnabled") as? Bool {
                return value
            }
            return true
        }
        set { UserDefaults.standard.set(newValue, forKey: "anonymousStatsEnabled") }
    }

    static var anonymousDiagnosticsNoticeShown: Bool {
        get { UserDefaults.standard.bool(forKey: "diagNoticeShown") }
        set { UserDefaults.standard.set(newValue, forKey: "diagNoticeShown") }
    }

    static var anonymousDiagnosticsExplicitChoice: Bool {
        get { UserDefaults.standard.bool(forKey: "diagUserChoice") }
        set { UserDefaults.standard.set(newValue, forKey: "diagUserChoice") }
    }

    static func setAnonymousStatsEnabledByUser(_ enabled: Bool) {
        anonymousDiagnosticsExplicitChoice = true
        anonymousDiagnosticsNoticeShown = true
        anonymousStatsEnabled = enabled
    }

    /// Random, resettable install ID used for anonymous diagnostics. Never hardware-derived.
    static var anonymousStatsInstallID: String {
        if let existing = UserDefaults.standard.string(forKey: "anonymousStatsInstallID"), UUID(uuidString: existing) != nil {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        UserDefaults.standard.set(fresh, forKey: "anonymousStatsInstallID")
        return fresh
    }

    @discardableResult
    static func resetAnonymousStatsInstallID() -> String {
        let fresh = UUID().uuidString.lowercased()
        UserDefaults.standard.set(fresh, forKey: "anonymousStatsInstallID")
        return fresh
    }

    /// Tracks whether this install already sent its one-time `first_launch` ping.
    static var anonymousStatsFirstLaunchSent: Bool {
        get { UserDefaults.standard.bool(forKey: "anonymousStatsFirstLaunchSent") }
        set { UserDefaults.standard.set(newValue, forKey: "anonymousStatsFirstLaunchSent") }
    }

    /// Tracks whether this install already sent its one-time `first_dictation` milestone.
    static var anonymousStatsFirstDictationSent: Bool {
        get { UserDefaults.standard.bool(forKey: "anonymousStatsFirstDictationSent") }
        set { UserDefaults.standard.set(newValue, forKey: "anonymousStatsFirstDictationSent") }
    }

    /// First UTC day this install ran with diagnostics enabled (for D1/D7 retention pings).
    static var anonymousStatsFirstSeenDay: String? {
        get { UserDefaults.standard.string(forKey: "anonymousStatsFirstSeenDay") }
        set { UserDefaults.standard.set(newValue, forKey: "anonymousStatsFirstSeenDay") }
    }

    static var anonymousStatsD1Sent: Bool {
        get { UserDefaults.standard.bool(forKey: "anonymousStatsD1Sent") }
        set { UserDefaults.standard.set(newValue, forKey: "anonymousStatsD1Sent") }
    }

    static var anonymousStatsD7Sent: Bool {
        get { UserDefaults.standard.bool(forKey: "anonymousStatsD7Sent") }
        set { UserDefaults.standard.set(newValue, forKey: "anonymousStatsD7Sent") }
    }

    /// Release update channel: `"stable"` (default) or `"beta"` (opt-in early fixes).
    static var updateChannel: String {
        get {
            UserDefaults.standard.string(forKey: "updateChannel") == "beta" ? "beta" : "stable"
        }
        set {
            UserDefaults.standard.set(newValue == "beta" ? "beta" : "stable", forKey: "updateChannel")
        }
    }

    /// Tracks whether the user explicitly subscribed to product updates from this Mac (UI convenience only).
    static var productUpdatesSubscribed: Bool {
        get { UserDefaults.standard.bool(forKey: "productUpdatesSubscribed") }
        set { UserDefaults.standard.set(newValue, forKey: "productUpdatesSubscribed") }
    }
}

/// Strictly allowlisted aggregate payload. Audio, transcripts, typed text, contacts, emails,
/// window contents, app names, screen terms, user IDs, and IP addresses cannot be represented here.
struct AnonymousStatsPayload: Codable, Equatable {
    let install_id: String
    let day: String
    let app_version: String
    let platform: String
    let os_version: String
    let channel: String
    let mode: String
    let dictation_count: Int?
    let error_code: String?
    let onboarding_step: String?
    let first_launch: Bool?
    let first_dictation: Bool?
    let latency_bucket: String?
    let retention_ping: String?

    init(
        install_id: String,
        day: String,
        app_version: String,
        platform: String = "macos",
        os_version: String = AnonymousStats.coarseOSVersion(),
        channel: String = "stable",
        mode: String,
        dictation_count: Int? = nil,
        error_code: String? = nil,
        onboarding_step: String? = nil,
        first_launch: Bool? = nil,
        first_dictation: Bool? = nil,
        latency_bucket: String? = nil,
        retention_ping: String? = nil
    ) {
        self.install_id = install_id
        self.day = day
        self.app_version = app_version
        self.platform = platform
        self.os_version = os_version
        self.channel = channel
        self.mode = mode
        self.dictation_count = dictation_count
        self.error_code = error_code
        self.onboarding_step = onboarding_step
        self.first_launch = first_launch
        self.first_dictation = first_dictation
        self.latency_bucket = latency_bucket
        self.retention_ping = retention_ping
    }
}

@MainActor
final class AnonymousStats {
    static let shared: AnonymousStats = {
        let stats = AnonymousStats()
        stats.isEnabled = { AnonymousStats.isLiveTelemetryAllowed() && Prefs.anonymousStatsEnabled }
        return stats
    }()

    var baseURL: () -> URL? = { AppIdentity.apiBaseURL ?? URL(string: "https://voice.sundayable.com") }
    var isEnabled: () -> Bool = { Prefs.anonymousStatsEnabled }
    var installID: () -> String = { Prefs.anonymousStatsInstallID }
    var updateChannel: () -> String = { Prefs.updateChannel }
    var hasSentFirstLaunch: () -> Bool = { Prefs.anonymousStatsFirstLaunchSent }
    var markFirstLaunchSent: () -> Void = { Prefs.anonymousStatsFirstLaunchSent = true }
    var hasSentFirstDictation: () -> Bool = { Prefs.anonymousStatsFirstDictationSent }
    var markFirstDictationSent: () -> Void = { Prefs.anonymousStatsFirstDictationSent = true }
    var firstSeenDay: () -> String? = { Prefs.anonymousStatsFirstSeenDay }
    var setFirstSeenDay: (String) -> Void = { Prefs.anonymousStatsFirstSeenDay = $0 }
    var hasSentD1: () -> Bool = { Prefs.anonymousStatsD1Sent }
    var markD1Sent: () -> Void = { Prefs.anonymousStatsD1Sent = true }
    var hasSentD7: () -> Bool = { Prefs.anonymousStatsD7Sent }
    var markD7Sent: () -> Void = { Prefs.anonymousStatsD7Sent = true }
    var now: () -> Date = { Date() }
    var sendRequest: (URLRequest) async throws -> Void = { request in
        guard AnonymousStats.isLiveTelemetryAllowed() else { return }
        let session = URLSession(configuration: .ephemeral)
        _ = try await session.data(for: request)
    }

    private var recordedStepsThisSession: Set<String> = []

    private static let utcDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func utcDay(_ date: Date = Date()) -> String {
        utcDayFormatter.string(from: date)
    }

    /// Prevents XCTest, Xcode Previews, and `.dev`/`.testrun`/`-qa` builds from sending live production telemetry.
    nonisolated static func isLiveTelemetryAllowed(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleID: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        if environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" { return false }
        if let id = bundleID?.lowercased(), !id.isEmpty {
            if id.hasSuffix(".dev") || id.contains(".testrun") || id.contains("-qa") || id.contains("-audit-") {
                return false
            }
        }
        return true
    }

    /// Coarse macOS version (`macOS 15.4`) — never includes build string, hostname, or device model.
    nonisolated static func coarseOSVersion(_ v: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        "macOS \(v.majorVersion).\(v.minorVersion)"
    }

    nonisolated static func appVersionString() -> String {
        let short = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    /// Enables default-ON diagnostics once on new installs and upgrades (unless the user already made an explicit choice).
    /// Returns true once when a one-time non-blocking notice should be displayed.
    @discardableResult
    static func applyDefaultOnMigrationIfNeeded() -> Bool {
        guard !Prefs.anonymousDiagnosticsNoticeShown else { return false }
        if !Prefs.anonymousDiagnosticsExplicitChoice {
            Prefs.anonymousStatsEnabled = true
        }
        Prefs.anonymousDiagnosticsNoticeShown = true
        return Prefs.anonymousStatsEnabled
    }

    /// Maps release-to-delivery latency (ms) onto coarse privacy-safe buckets.
    nonisolated static func latencyBucket(ms: Double?) -> String? {
        guard let ms, ms.isFinite, ms >= 0 else { return nil }
        if ms < 500 { return "lt_500ms" }
        if ms < 1_000 { return "500ms_1s" }
        if ms < 2_000 { return "1s_2s" }
        if ms < 5_000 { return "2s_5s" }
        if ms < 10_000 { return "5s_10s" }
        return "gt_10s"
    }

    /// Maps internal error codes onto a strict fixed allowlist so raw messages or text can never leak.
    nonisolated static func coarseErrorCode(_ raw: String?) -> String {
        guard let code = raw?.lowercased(), !code.isEmpty else { return "unknown" }
        if code.contains("model_download") || code.contains("low_disk") { return "model_download_failed" }
        if code.contains("local_model") { return "local_model_missing" }
        if code.contains("402") || code.contains("payment_required") { return "http_402" }
        if code.contains("403") || code.contains("forbidden") || code.contains("not_invited") { return "http_403" }
        if code.contains("500") || code.contains("502") || code.contains("503") || code.contains("504") || code.contains("5xx") || code.contains("server_error") {
            return "http_5xx"
        }
        if code.contains("crash") { return "crash" }
        if code.contains("hang") { return "hang" }
        if code.contains("no_speech") { return "no_speech" }
        if code.contains("too_short") { return "too_short" }
        if code == "microphone_silent" { return "microphone_silent" }
        if code.contains("microphone") || code.contains("mic") { return "mic_denied" }
        if code.contains("accessibility") || code == "ax_missing" { return "ax_missing" }
        if code.contains("input_monitoring") { return "input_monitoring_missing" }
        if code.contains("permission") { return "permission_denied" }
        if code.contains("subscription") { return "subscription_required" }
        if code.contains("rate_limited") || code.contains("429") { return "rate_limited" }
        if code.contains("quota") { return "quota_exceeded" }
        if code.contains("stt_") || code.contains("transcription_failed") { return "stt_error" }
        if code.contains("local_empty") { return "local_empty_transcript" }
        if code.contains("interrupted") { return "interrupted_saved" }
        if code.contains("paste") { return "paste_failed" }
        if code.contains("secure_field") { return "secure_field" }
        if code.contains("audio_saved") { return "audio_saved" }
        if code.contains("update_check") { return "update_check_failed" }
        if code.contains("network") || code.contains("timeout") || code.contains("connection") { return "network" }
        if code.contains("client_error") { return "client_error" }
        return "unknown"
    }

    static func stepName(_ step: OnboardingStep) -> String {
        switch step {
        case .signIn: return "start"
        case .proUpgrade: return "pro_upgrade"
        case .permissions: return "permissions"
        case .mic: return "mic"
        case .keys: return "keys"
        case .localModel: return "local_model"
        case .connect: return "connect"
        case .voice: return "voice"
        case .tryIt: return "try_it"
        case .done: return "done"
        }
    }

    func recordDictation(localMode: Bool, latencyMS: Double? = nil) {
        guard isEnabled() else { return }
        ensureFirstSeenDay()
        let isFirst = !hasSentFirstDictation()
        if isFirst { markFirstDictationSent() }
        send(
            localMode: localMode,
            dictationCount: 1,
            errorCode: nil,
            onboardingStep: nil,
            firstLaunch: nil,
            firstDictation: isFirst ? true : nil,
            latencyBucket: Self.latencyBucket(ms: latencyMS),
            retentionPing: nil
        )
    }

    func recordError(_ rawCode: String?, localMode: Bool) {
        guard isEnabled() else { return }
        ensureFirstSeenDay()
        let code = Self.coarseErrorCode(rawCode)
        send(
            localMode: localMode,
            dictationCount: nil,
            // The anonymous endpoint has a fixed allowlist. Diagnostics keep the precise code.
            errorCode: code == "microphone_silent" ? "client_error" : code,
            onboardingStep: nil,
            firstLaunch: nil,
            firstDictation: nil,
            latencyBucket: nil,
            retentionPing: nil
        )
    }

    func recordOnboardingStep(_ step: OnboardingStep, localMode: Bool, deduplicateInSession: Bool = false) {
        guard isEnabled() else { return }
        let name = Self.stepName(step)
        if deduplicateInSession {
            guard !recordedStepsThisSession.contains(name) else { return }
            recordedStepsThisSession.insert(name)
        }
        ensureFirstSeenDay()
        send(
            localMode: localMode,
            dictationCount: nil,
            errorCode: nil,
            onboardingStep: name,
            firstLaunch: nil,
            firstDictation: nil,
            latencyBucket: nil,
            retentionPing: nil
        )
    }

    /// Sends a single `first_launch` ping per install when anonymous diagnostics are enabled.
    /// Zero network traffic when `isEnabled()` is false.
    func recordFirstLaunchIfNeeded(localMode: Bool) {
        guard isEnabled() else { return }
        ensureFirstSeenDay()
        guard !hasSentFirstLaunch() else { return }
        markFirstLaunchSent()
        send(
            localMode: localMode,
            dictationCount: nil,
            errorCode: nil,
            onboardingStep: nil,
            firstLaunch: true,
            firstDictation: nil,
            latencyBucket: nil,
            retentionPing: nil
        )
    }

    /// Emits coarse D1 and D7 retention pings based on UTC days elapsed since `firstSeenDay`.
    func recordRetentionIfNeeded(localMode: Bool) {
        guard isEnabled() else { return }
        let todayStr = Self.utcDay(now())
        guard let firstStr = firstSeenDay(),
              let firstDate = Self.utcDayFormatter.date(from: firstStr),
              let todayDate = Self.utcDayFormatter.date(from: todayStr) else {
            setFirstSeenDay(todayStr)
            return
        }
        let elapsedDays = Int(todayDate.timeIntervalSince(firstDate) / 86_400)
        if elapsedDays >= 1, !hasSentD1() {
            markD1Sent()
            send(localMode: localMode, dictationCount: nil, errorCode: nil, onboardingStep: nil,
                 firstLaunch: nil, firstDictation: nil, latencyBucket: nil, retentionPing: "d1")
        }
        if elapsedDays >= 7, !hasSentD7() {
            markD7Sent()
            send(localMode: localMode, dictationCount: nil, errorCode: nil, onboardingStep: nil,
                 firstLaunch: nil, firstDictation: nil, latencyBucket: nil, retentionPing: "d7")
        }
    }

    private func ensureFirstSeenDay() {
        if firstSeenDay() == nil {
            setFirstSeenDay(Self.utcDay(now()))
        }
    }

    private func send(
        localMode: Bool,
        dictationCount: Int?,
        errorCode: String?,
        onboardingStep: String?,
        firstLaunch: Bool?,
        firstDictation: Bool?,
        latencyBucket: String?,
        retentionPing: String?
    ) {
        // Hard privacy gate: when OFF, zero diagnostics network traffic ever leaves this Mac.
        guard isEnabled(), let base = baseURL() else { return }
        let payload = AnonymousStatsPayload(
            install_id: installID(),
            day: Self.utcDay(now()),
            app_version: Self.appVersionString(),
            platform: "macos",
            os_version: Self.coarseOSVersion(),
            channel: updateChannel(),
            mode: localMode ? "local" : "pro",
            dictation_count: dictationCount,
            error_code: errorCode,
            onboarding_step: onboardingStep,
            first_launch: firstLaunch,
            first_dictation: firstDictation,
            latency_bucket: latencyBucket,
            retention_ping: retentionPing
        )
        guard let body = try? JSONEncoder().encode(payload) else { return }
        var req = URLRequest(url: base.appendingPathComponent("api/stats"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let transport = sendRequest
        Task { try? await transport(req) }
    }
}

/// Pure, deterministic state machine for the main-thread hang watchdog.
/// Distinguishes real main-thread stalls from macOS App Nap, timer coalescing, Dark Wake, or
/// system suspend gaps by requiring consecutive on-cadence ticks to observe the same actively
/// in-flight ping unanswered for at least `hangThresholdSeconds`.
struct MainThreadHangWatchdogState: Sendable {
    enum Action: Equatable, Sendable {
        case noop
        case sendPing(UInt64)
        case reportHang
    }

    let hangThresholdSeconds: TimeInterval
    let maxTickGapSeconds: TimeInterval
    let requiredConsecutiveTicks: Int

    private(set) var isPaused = false
    private(set) var reportedHangThisSession = false
    private var lastTickUptime: TimeInterval
    private var pendingPingID: UInt64?
    private var pendingPingSentAt: TimeInterval?
    private var nextPingID: UInt64 = 1
    private var consecutiveUnansweredTicks = 0

    init(
        startUptime: TimeInterval,
        hangThresholdSeconds: TimeInterval = 9.0,
        maxTickGapSeconds: TimeInterval = 4.5,
        requiredConsecutiveTicks: Int = 4
    ) {
        self.lastTickUptime = startUptime
        self.hangThresholdSeconds = hangThresholdSeconds
        self.maxTickGapSeconds = maxTickGapSeconds
        self.requiredConsecutiveTicks = requiredConsecutiveTicks
    }

    mutating func setPaused(_ paused: Bool, at now: TimeInterval) {
        isPaused = paused
        lastTickUptime = now
        pendingPingID = nil
        pendingPingSentAt = nil
        consecutiveUnansweredTicks = 0
    }

    mutating func receivePong(pingID: UInt64) {
        guard pendingPingID == pingID else { return }
        pendingPingID = nil
        pendingPingSentAt = nil
        consecutiveUnansweredTicks = 0
    }

    mutating func tick(at now: TimeInterval) -> Action {
        let delta = now - lastTickUptime
        lastTickUptime = now

        guard !isPaused else {
            pendingPingID = nil
            pendingPingSentAt = nil
            consecutiveUnansweredTicks = 0
            return .noop
        }

        // A negative delta (clock anomaly) or oversized gap (> maxTickGapSeconds) means the timer
        // itself was delayed by App Nap, timer coalescing, Dark Wake, or system suspend.
        // Never treat process/timer suspension as a main-thread hang; start a fresh probe instead.
        if delta < 0 || delta > maxTickGapSeconds {
            pendingPingID = nil
            pendingPingSentAt = nil
            consecutiveUnansweredTicks = 0
            return beginPing(at: now)
        }

        guard let sentAt = pendingPingSentAt else {
            return beginPing(at: now)
        }

        consecutiveUnansweredTicks += 1
        if !reportedHangThisSession,
           consecutiveUnansweredTicks >= requiredConsecutiveTicks,
           (now - sentAt) >= hangThresholdSeconds {
            reportedHangThisSession = true
            return .reportHang
        }
        return .noop
    }

    private mutating func beginPing(at now: TimeInterval) -> Action {
        let id = nextPingID
        nextPingID &+= 1
        pendingPingID = id
        pendingPingSentAt = now
        consecutiveUnansweredTicks = 0
        return .sendPing(id)
    }
}

/// Captures anonymous coarse crash/hang signals via MetricKit + local .ips timestamps + a lightweight main-thread watchdog.
/// Respects `Prefs.anonymousStatsEnabled` strictly and never sends stack traces, paths, or user content.
final class AnonymousHealthMonitor: NSObject, MXMetricManagerSubscriber {
    static let shared = AnonymousHealthMonitor()

    private var started = false
    private var localModeProvider: @MainActor () -> Bool = { true }
    private var watchdogTimer: DispatchSourceTimer?
    private let watchdogQueue = DispatchQueue(label: "SundayVoice.hang-watchdog", qos: .utility)
    private let watchdogLock = NSLock()
    private var watchdogState = MainThreadHangWatchdogState(startUptime: ProcessInfo.processInfo.systemUptime)
    private var sleepObservers: [NSObjectProtocol] = []

    @MainActor
    func start(localModeProvider: @escaping @MainActor () -> Bool) {
        guard !started, AnonymousStats.isLiveTelemetryAllowed() else { return }
        started = true
        self.localModeProvider = localModeProvider
        MXMetricManager.shared.add(self)
        startWatchdog()
        Task { await checkRecentCrashFiles() }
    }

    private func withWatchdogState<T>(_ body: (inout MainThreadHangWatchdogState) -> T) -> T {
        watchdogLock.lock()
        defer { watchdogLock.unlock() }
        return body(&watchdogState)
    }

    @MainActor
    private func startWatchdog() {
        withWatchdogState { state in
            state = MainThreadHangWatchdogState(startUptime: ProcessInfo.processInfo.systemUptime)
        }
        let nc = NSWorkspace.shared.notificationCenter
        sleepObservers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.withWatchdogState { $0.setPaused(true, at: ProcessInfo.processInfo.systemUptime) }
        })
        sleepObservers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.withWatchdogState { $0.setPaused(false, at: ProcessInfo.processInfo.systemUptime) }
        })
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let action = self.withWatchdogState { $0.tick(at: now) }
            switch action {
            case .noop:
                break
            case .sendPing(let pingID):
                DispatchQueue.main.async { [weak self] in
                    self?.withWatchdogState { $0.receivePong(pingID: pingID) }
                }
            case .reportHang:
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastWatchdogHangDefaultsKey)
                Task { @MainActor in
                    AnonymousStats.shared.recordError("hang", localMode: self.localModeProvider())
                }
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    nonisolated static let lastIPSCrashDefaultsKey = "anonymousStatsLastIPSCrashAt"
    nonisolated static let lastWatchdogHangDefaultsKey = "anonymousStatsLastWatchdogHangAt"

    /// Prevents double-counting the same crash when both local `.ips` scan (immediate on next launch)
    /// and MetricKit (~24h delayed batch) observe a crash within the same diagnostic window.
    nonisolated static func shouldReportMetricKitCrash(
        payloadStart: Date,
        payloadEnd: Date,
        lastIPSReportedAt: TimeInterval?,
        graceSeconds: TimeInterval = 300
    ) -> Bool {
        guard let reported = lastIPSReportedAt else { return true }
        let start = payloadStart.timeIntervalSince1970 - graceSeconds
        let end = payloadEnd.timeIntervalSince1970 + graceSeconds
        return !(reported >= start && reported <= end)
    }

    /// Prevents 24h-delayed MetricKit payloads from an earlier app version/build from being
    /// attributed to a newly installed version after an auto-update.
    nonisolated static func matchesCurrentAppBuild(
        diagnosticVersion: String?,
        diagnosticBuild: String?,
        currentVersion: String?,
        currentBuild: String?
    ) -> Bool {
        let diagBuild = diagnosticBuild?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let curBuild = currentBuild?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !diagBuild.isEmpty && !curBuild.isEmpty {
            return diagBuild == curBuild
        }
        let diagVer = diagnosticVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let curVer = currentVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !diagVer.isEmpty && !curVer.isEmpty {
            return diagVer == curVer
        }
        return true
    }

    /// Filters MetricKit hang diagnostics so brief micro-hitches (<5s), stale-version payloads,
    /// and hangs already reported by the in-process watchdog do not trigger false release holds.
    nonisolated static func shouldReportMetricKitHang(
        hangDurationSeconds: Double,
        payloadStart: Date,
        payloadEnd: Date,
        lastWatchdogHangAt: TimeInterval?,
        diagnosticVersion: String?,
        diagnosticBuild: String?,
        currentVersion: String?,
        currentBuild: String?,
        minimumHangSeconds: Double = 5.0,
        graceSeconds: TimeInterval = 300
    ) -> Bool {
        guard hangDurationSeconds.isFinite, hangDurationSeconds >= minimumHangSeconds else { return false }
        guard matchesCurrentAppBuild(
            diagnosticVersion: diagnosticVersion,
            diagnosticBuild: diagnosticBuild,
            currentVersion: currentVersion,
            currentBuild: currentBuild
        ) else { return false }
        return shouldReportMetricKitCrash(
            payloadStart: payloadStart,
            payloadEnd: payloadEnd,
            lastIPSReportedAt: lastWatchdogHangAt,
            graceSeconds: graceSeconds
        )
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let lastIPSCrash = UserDefaults.standard.object(forKey: Self.lastIPSCrashDefaultsKey) as? Double
        let lastWatchdogHang = UserDefaults.standard.object(forKey: Self.lastWatchdogHangDefaultsKey) as? Double
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        var hasCrash = false
        var hasHang = false
        for payload in payloads {
            if let crashes = payload.crashDiagnostics,
               crashes.contains(where: {
                   Self.matchesCurrentAppBuild(
                       diagnosticVersion: $0.applicationVersion,
                       diagnosticBuild: $0.metaData.applicationBuildVersion,
                       currentVersion: currentVersion,
                       currentBuild: currentBuild
                   )
               }),
               Self.shouldReportMetricKitCrash(
                   payloadStart: payload.timeStampBegin,
                   payloadEnd: payload.timeStampEnd,
                   lastIPSReportedAt: lastIPSCrash
               ) {
                hasCrash = true
            }
            if let hangs = payload.hangDiagnostics,
               hangs.contains(where: {
                   Self.shouldReportMetricKitHang(
                       hangDurationSeconds: $0.hangDuration.converted(to: .seconds).value,
                       payloadStart: payload.timeStampBegin,
                       payloadEnd: payload.timeStampEnd,
                       lastWatchdogHangAt: lastWatchdogHang,
                       diagnosticVersion: $0.applicationVersion,
                       diagnosticBuild: $0.metaData.applicationBuildVersion,
                       currentVersion: currentVersion,
                       currentBuild: currentBuild
                   )
               }) {
                hasHang = true
            }
        }
        guard hasCrash || hasHang else { return }
        Task { @MainActor in
            let local = self.localModeProvider()
            if hasCrash { AnonymousStats.shared.recordError("crash", localMode: local) }
            if hasHang { AnonymousStats.shared.recordError("hang", localMode: local) }
        }
    }

    @MainActor
    private func checkRecentCrashFiles() async {
        guard Prefs.anonymousStatsEnabled else { return }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SundayVoice/Diagnostics/anonymous", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let marker = appSupport.appendingPathComponent("anon-crash-since")
        guard let raw = try? String(contentsOf: marker, encoding: .utf8), let since = Double(raw) else {
            try? String(Date().timeIntervalSince1970).write(to: marker, atomically: true, encoding: .utf8)
            return
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        var latest = since
        var found = false
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        for file in files.filter({ $0.pathExtension == "ips" && $0.lastPathComponent.hasPrefix(AppIdentity.name) }).suffix(10) {
            guard let attrs = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let date = attrs.contentModificationDate,
                  date.timeIntervalSince1970 > since,
                  date > Date().addingTimeInterval(-7 * 86_400),
                  (attrs.fileSize ?? 0) < 2_000_000,
                  let data = try? Data(contentsOf: file),
                  CrashSummary.extract(data, bundleID: bundleID) != nil else { continue }
            latest = max(latest, date.timeIntervalSince1970)
            found = true
        }
        if found {
            UserDefaults.standard.set(latest, forKey: Self.lastIPSCrashDefaultsKey)
            AnonymousStats.shared.recordError("crash", localMode: localModeProvider())
        }
        try? String(latest).write(to: marker, atomically: true, encoding: .utf8)
    }
}

enum FeedbackError: Error, Equatable {
    case emptyMessage
    case invalidEmail
    case networkFailed
}

/// In-app "Report a problem / Send feedback" client. Works in Free Local Mode (signed out) and Pro (signed in).
/// Diagnostic logs are attached ONLY when the user explicitly opts in (`attachLogs == true`).
@MainActor
final class FeedbackClient {
    static let shared = FeedbackClient()

    enum Category: String {
        case bug
        case feedback
    }

    var baseURL: () -> URL? = { AppIdentity.apiBaseURL ?? URL(string: "https://voice.sundayable.com") }
    var sendRequest: (URLRequest) async throws -> (Data, URLResponse) = { request in
        try await URLSession(configuration: .ephemeral).data(for: request)
    }

    func submit(
        id: String = UUID().uuidString.lowercased(),
        category: Category,
        message: String,
        contactEmail: String?,
        attachLogs: Bool,
        logs: String?,
        localMode: Bool,
        bearerToken: String? = nil
    ) async throws {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, trimmed.count <= 5_000 else { throw FeedbackError.emptyMessage }
        let cleanEmail = contactEmail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanEmail.isEmpty && !ProductUpdatesClient.isValidEmail(cleanEmail) {
            throw FeedbackError.invalidEmail
        }
        guard let base = baseURL() else { throw FeedbackError.networkFailed }

        var payload: [String: Any] = [
            "id": id,
            "category": category.rawValue,
            "message": trimmed,
            "attach_logs": attachLogs,
            "platform": "macos",
            "app_version": AnonymousStats.appVersionString(),
            "os_version": AnonymousStats.coarseOSVersion(),
            "channel": Prefs.updateChannel,
            "mode": localMode ? "local" : "pro",
        ]
        if !cleanEmail.isEmpty { payload["contact_email"] = cleanEmail }
        if attachLogs, let logs, !logs.isEmpty { payload["logs"] = String(logs.prefix(32_000)) }
        if Prefs.anonymousStatsEnabled { payload["install_id"] = Prefs.anonymousStatsInstallID }

        var req = URLRequest(url: base.appendingPathComponent("api/feedback"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await sendRequest(req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw FeedbackError.networkFailed }
    }
}

enum ProductUpdatesError: Error, Equatable {
    case invalidEmail
    case consentRequired
    case networkFailed
}

/// Optional CASL-compliant product updates subscription client.
/// Never auto-subscribes on Google sign-in; requires explicit user email + consent checkbox.
@MainActor
final class ProductUpdatesClient {
    static let shared = ProductUpdatesClient()

    enum Source: String {
        case onboardingDone = "onboarding_done"
        case settingsAccount = "settings_account"
    }

    var baseURL: () -> URL? = { AppIdentity.apiBaseURL ?? URL(string: "https://voice.sundayable.com") }
    var sendRequest: (URLRequest) async throws -> (Data, URLResponse) = { request in
        try await URLSession(configuration: .ephemeral).data(for: request)
    }

    static func isValidEmail(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 254 else { return false }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[0].contains(" ") else { return false }
        let domain = parts[1]
        guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix("."), !domain.contains(" ") else { return false }
        return domain.split(separator: ".").last.map { $0.count >= 2 } ?? false
    }

    func subscribe(email: String, consent: Bool, source: Source, locale: String = UILanguage.code) async throws {
        guard consent else { throw ProductUpdatesError.consentRequired }
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidEmail(normalized) else { throw ProductUpdatesError.invalidEmail }
        guard let base = baseURL() else { throw ProductUpdatesError.networkFailed }

        var req = URLRequest(url: base.appendingPathComponent("api/updates/subscribe"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "email": normalized,
            "consent": true,
            "source": source.rawValue,
            "locale": locale == "ko" ? "ko" : "en",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await sendRequest(req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw ProductUpdatesError.networkFailed }
    }
}
