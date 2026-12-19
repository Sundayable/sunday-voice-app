import AppKit
import Combine
import CoreGraphics
import OSLog
import Sparkle
import UserNotifications

struct ServerVersionInfo: Equatable {
    let version: String
    let build: String
    let recommended: Bool
}

enum UpdateVersionCheck {
    private static func parseSemver(_ raw: String) -> [Int]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V")) ? String(trimmed.dropFirst()) : trimmed
        let parts = clean.split(separator: ".")
        guard parts.count >= 2, parts.count <= 4 else { return nil }
        var nums: [Int] = []
        for p in parts {
            guard let n = Int(p), n >= 0 else { return nil }
            nums.append(n)
        }
        return nums
    }

    static func isBehind(currentVersion: String, currentBuild: String, latestVersion: String, latestBuild: String) -> Bool {
        if let cur = parseSemver(currentVersion), let lat = parseSemver(latestVersion) {
            let count = max(cur.count, lat.count)
            for i in 0..<count {
                let cv = i < cur.count ? cur[i] : 0
                let lv = i < lat.count ? lat[i] : 0
                if cv != lv { return cv < lv }
            }
        }
        if let cb = Int(currentBuild.trimmingCharacters(in: .whitespacesAndNewlines)),
           let lb = Int(latestBuild.trimmingCharacters(in: .whitespacesAndNewlines)),
           cb > 0, lb > 0 {
            return cb < lb
        }
        return false
    }

    private struct VersionAPIResponse: Decodable {
        struct MacChannel: Decodable {
            let version: String
            let build: String
        }
        struct MacSection: Decodable {
            let stable: MacChannel
            let beta: MacChannel
            let minRecommendedVersion: String?
            let minRecommendedBuild: String?
        }
        let mac: MacSection
    }

    static func parseVersionResponse(
        _ data: Data,
        channel: String,
        currentVersion: String,
        currentBuild: String
    ) -> ServerVersionInfo? {
        guard let decoded = try? JSONDecoder().decode(VersionAPIResponse.self, from: data) else { return nil }
        let isBeta = channel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "beta"
        let target = isBeta ? decoded.mac.beta : decoded.mac.stable
        guard isBehind(currentVersion: currentVersion, currentBuild: currentBuild, latestVersion: target.version, latestBuild: target.build) else {
            return nil
        }
        let recommended: Bool
        if let minVer = decoded.mac.minRecommendedVersion, let minBuild = decoded.mac.minRecommendedBuild {
            recommended = isBehind(currentVersion: currentVersion, currentBuild: currentBuild, latestVersion: minVer, latestBuild: minBuild)
        } else {
            recommended = false
        }
        return ServerVersionInfo(version: target.version, build: target.build, recommended: recommended)
    }
}

enum UpdateDeferralError: LocalizedError {
    case busy
    var errorDescription: String? { "Update deferred while recording or transcribing." }
}

/// Non-sensitive local runtime status marker so external install helpers (`scripts/install-mac.sh`)
/// never kill or replace Sunday Voice mid-meeting or mid-transcription.
enum RuntimeActivityMarker {
    struct Status: Codable, Equatable {
        let pid: Int32
        let active: Bool
        let kind: String
        let updatedAt: TimeInterval
    }

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppIdentity.bundleID.hasSuffix(".dev")
                ? "SundayVoice.dev/runtime-activity.json" : "SundayVoice/runtime-activity.json")
    }

    static func update(activeKind: String?, url: URL = defaultURL, pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        if let kind = activeKind {
            let status = Status(pid: pid, active: true, kind: kind, updatedAt: Date().timeIntervalSince1970)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(status)
                try data.write(to: url, options: [.atomic])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {}
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Gentle update reminders + silent background auto-install + recording/transcription deferral for a menu-bar app (Sparkle).
/// Never checks in the background, pops an update dialog, or relaunches the app while a meeting
/// recording, offline meeting transcription, or dictation is active. Postponed or staged silent installs run once idle
/// (or on next quit/relaunch).
@MainActor
final class UpdateReminder: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate, UNUserNotificationCenterDelegate {
    static let notificationID = "sunday-voice-update-available"
    static let meetingNotificationPrefix = "sunday-voice-meeting-ready."
    private var meetingNotificationPermission: Task<Bool, Never>?
    var openMeetingForNotification: (String) -> Void = { _ in }
    static let lastLaunchedVersionKey = "lastLaunchedAppVersion"
    static let lastLaunchedBuildKey = "lastLaunchedAppBuild"
    static let lastFloatingPromptVersionKey = "lastUpdateBannerPromptVersion"
    static let lastFloatingPromptAtKey = "lastUpdateBannerPromptAt"
    static let floatingBannerCooldown: TimeInterval = 24 * 3600
    static let serverVersionCheckInterval: TimeInterval = 4 * 3600
    private let log = Logger(subsystem: "ca.sundayable.sunday-voice", category: "updates")

    /// Default system idle duration before silently installing a downloaded background update on a long-running menu-bar app.
    static var defaultIdleInstallThreshold: TimeInterval {
        #if DEBUG
        if let env = ProcessInfo.processInfo.environment["SV_TEST_IDLE_INSTALL_SECONDS"], let v = Double(env), v >= 0 {
            return v
        }
        if let pref = UserDefaults.standard.object(forKey: "SVTestIdleInstallSeconds") as? Double, pref >= 0 {
            return pref
        }
        #endif
        return 300
    }

    /// Version offered by a scheduled check, `/api/version`, or staged for silent install (drives the menu item & banners).
    @Published private(set) var availableVersion: String? { didSet { if oldValue != availableVersion { onChange?(availableVersion) } } }
    /// Version whose Sparkle relaunch was postponed because a recording or transcription was active.
    private(set) var deferredRelaunchVersion: String?
    private var deferredInstallHandler: (() -> Void)?
    /// Version already downloaded in the background and staged to install silently on quit or once idle.
    @Published private(set) var stagedAutoInstallVersion: String?
    private var stagedInstallReply: ((SPUUserUpdateChoice) -> Void)?
    private var automaticDownloadInFlight = false
    private var reconnectingToInstaller = false
    private var resolvingStagedInstall = false
    private var idleInstallTimer: Timer?
    private var serverCheckTimer: Timer?

    var onChange: ((String?) -> Void)?
    var reconnectToInstaller: () -> Void = {}
    /// True while a meeting recording, meeting transcription, or dictation is in progress.
    var isBusy: () -> Bool = { false }
    /// True while an interactive Sunday Voice window (Settings, Onboarding, Vocabulary, Bug Report) is open.
    var hasVisibleWindow: () -> Bool = { false }
    /// True when automatic background install is enabled (respects Settings toggle / `SUAutomaticallyUpdate`).
    var isAutoInstallEnabled: () -> Bool = { Prefs.automaticallyInstallUpdates }
    /// Seconds since last keyboard/mouse activity on this Mac (injectable for tests).
    var systemIdleSeconds: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
    }
    var idleInstallThreshold: TimeInterval = UpdateReminder.defaultIdleInstallThreshold
    var idleCheckInterval: TimeInterval = 30
    /// Brings Sparkle's update window into focus (`checkForUpdates`).
    var showUpdate: () -> Void = {}
    /// Posts the notification; replaced in tests.
    var notify: (String) -> Void = UpdateReminder.postNotification

    static let stableFeedURL = "https://voice.sundayable.com/appcast.xml"
    static let betaFeedURL = "https://voice.sundayable.com/appcast-beta.xml"

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        #if DEBUG
        if let env = ProcessInfo.processInfo.environment["SV_TEST_APPCAST_URL"], !env.isEmpty { return env }
        if let pref = UserDefaults.standard.string(forKey: "SVTestAppcastURL"), !pref.isEmpty { return pref }
        #endif
        if UserDefaults.standard.string(forKey: "updateChannel") == "beta" {
            return Self.betaFeedURL
        }
        return nil
    }

    // MARK: post-update "What's new" detection

    /// Detects whether this launch is a newer build than the previous launch so the app can show a small
    /// "Updated · See what's new" note. Never fires on brand-new installs, same-version relaunches, or downgrades.
    static func detectJustUpdated(
        currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        currentBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        onboardingCompleted: Bool = Prefs.onboardingCompleted,
        defaults: UserDefaults = .standard
    ) -> String? {
        guard !currentVersion.isEmpty else { return nil }
        let prevVersion = defaults.string(forKey: lastLaunchedVersionKey)
        let prevBuild = defaults.string(forKey: lastLaunchedBuildKey)
        defaults.set(currentVersion, forKey: lastLaunchedVersionKey)
        defaults.set(currentBuild, forKey: lastLaunchedBuildKey)

        guard let prevVersion else {
            // Existing user upgrading from a pre-0.3.35 release that had not yet persisted `lastLaunchedAppVersion`.
            if onboardingCompleted && defaults.bool(forKey: "SUHasLaunchedBefore") {
                return currentVersion
            }
            return nil
        }

        if let curNum = Int(currentBuild), let prevNum = Int(prevBuild ?? "") {
            return curNum > prevNum ? currentVersion : nil
        }
        return currentVersion != prevVersion ? currentVersion : nil
    }

    static let defaultWebHome = URL(string: "https://voice.sundayable.com")!

    static func whatsNewURL(
        version: String,
        languageCode: String = UILanguage.code,
        webHome: URL? = AppIdentity.apiBaseURL
    ) -> URL {
        let base = webHome ?? defaultWebHome
        let path = languageCode.lowercased().hasPrefix("ko") ? "/ko/updates" : "/updates"
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = path
        components?.query = nil
        let raw = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = raw.hasPrefix("v") || raw.hasPrefix("V") ? String(raw.dropFirst()) : raw
        let allowed = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ._-")
        if !stripped.isEmpty, stripped.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            components?.fragment = "v\(stripped)"
        } else {
            components?.fragment = nil
        }
        if let url = components?.url {
            return url
        }
        return URL(string: path == "/ko/updates" ? "https://voice.sundayable.com/ko/updates" : "https://voice.sundayable.com/updates")!
    }

    // MARK: server-side version check & floating banner rate-limiting

    static func shouldShowFloatingBanner(
        for version: String,
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) -> Bool {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lastVersion = defaults.string(forKey: lastFloatingPromptVersionKey)
        let lastAt = defaults.double(forKey: lastFloatingPromptAtKey)
        if lastVersion != trimmed || lastAt <= 0 { return true }
        return now.timeIntervalSince1970 - lastAt >= floatingBannerCooldown
    }

    static func recordFloatingBannerShown(
        for version: String,
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        defaults.set(version.trimmingCharacters(in: .whitespacesAndNewlines), forKey: lastFloatingPromptVersionKey)
        defaults.set(now.timeIntervalSince1970, forKey: lastFloatingPromptAtKey)
    }

    func dismissFloatingBanner(for version: String, now: Date = Date(), defaults: UserDefaults = .standard) {
        Self.recordFloatingBannerShown(for: version, now: now, defaults: defaults)
    }

    func startPeriodicServerVersionChecks() {
        serverCheckTimer?.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            Task { @MainActor in await self?.checkServerVersion() }
        }
        serverCheckTimer = Timer.scheduledTimer(withTimeInterval: Self.serverVersionCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkServerVersion() }
        }
    }

    func checkServerVersion(
        currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        currentBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        channel: String = Prefs.updateChannel,
        baseURL: URL? = AppIdentity.apiBaseURL
    ) async {
        guard !isBusy(), !currentVersion.isEmpty else { return }
        let base = baseURL ?? Self.defaultWebHome
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = "/api/version"
        guard let url = components?.url else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("Sunday Voice/\(currentBuild.isEmpty ? currentVersion : currentBuild) (macOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            if let found = UpdateVersionCheck.parseVersionResponse(
                data,
                channel: channel,
                currentVersion: currentVersion,
                currentBuild: currentBuild
            ) {
                if stagedAutoInstallVersion == nil {
                    availableVersion = found.version
                }
            } else if stagedAutoInstallVersion == nil, deferredRelaunchVersion == nil {
                availableVersion = nil
            }
        } catch {
            // Non-fatal: Sparkle continues its own scheduled checks.
        }
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // Explicit user-initiated "Check for Updates…" is allowed; scheduled background checks defer while busy.
        guard updateCheck != .updates else { return }
        try MainActor.assumeIsolated {
            if self.isBusy() && !self.reconnectingToInstaller {
                self.log.notice("sparkle_check_deferred reason=active_recording_or_transcription")
                throw UpdateDeferralError.busy
            }
            if updateCheck == .updatesInBackground && !self.reconnectingToInstaller {
                self.automaticDownloadInFlight = self.isAutoInstallEnabled()
            }
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        MainActor.assumeIsolated { self.stageSilentInstall(version: version) }
        // End the automatic cycle so the next driver can reconnect to the existing installer.
        // Only the user driver can send Sparkle an explicit .skip choice to cancel installation on quit.
        return false
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        MainActor.assumeIsolated { self.finishUpdateCycle(error: error) }
    }

    func stageSilentInstall(version: String) {
        stagedAutoInstallVersion = version
        availableVersion = version
        log.notice("sparkle_auto_install_staged version=\(version, privacy: .public)")
    }

    func finishUpdateCycle(error: Error?) {
        automaticDownloadInFlight = false
        if resolvingStagedInstall {
            resolvingStagedInstall = false
            if error == nil {
                stagedAutoInstallVersion = nil
                clear()
            }
            return
        }
        if reconnectingToInstaller {
            reconnectingToInstaller = false
            // A completed reconnection without an installing item means there is no staged installer.
            if error == nil {
                stagedAutoInstallVersion = nil
                clear()
            }
            return
        }
        reconnectIfNeeded()
    }

    func reconnectIfNeeded() {
        guard stagedAutoInstallVersion != nil, stagedInstallReply == nil,
              !reconnectingToInstaller, !resolvingStagedInstall else { return }
        reconnectingToInstaller = true
        reconnectToInstaller()
    }

    /// Handles only the installer left behind by Sparkle's previous automatic download.
    func takeOverStagedInstall(version: String, reply: @escaping (SPUUserUpdateChoice) -> Void) -> Bool {
        guard reconnectingToInstaller || stagedAutoInstallVersion == version else { return false }
        reconnectingToInstaller = false
        stagedInstallReply = reply
        if !cancelStagedInstallIfDisabled(), !flushStagedAutoInstallIfIdle() {
            startIdleInstallTimer()
        }
        return true
    }

    @discardableResult
    func cancelStagedInstallIfDisabled() -> Bool {
        guard !isAutoInstallEnabled() else { return false }
        return resolveStagedInstall(.skip)
    }

    private func startIdleInstallTimer() {
        idleInstallTimer?.invalidate()
        let interval = max(1, min(idleCheckInterval, max(1, idleInstallThreshold / 2)))
        idleInstallTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.cancelStagedInstallIfDisabled() {
                    self.flushStagedAutoInstallIfIdle()
                }
            }
        }
    }

    @discardableResult
    func flushStagedAutoInstallIfIdle() -> Bool {
        guard isAutoInstallEnabled(), !isBusy(), !hasVisibleWindow(), systemIdleSeconds() >= idleInstallThreshold else {
            return false
        }
        return resolveStagedInstall(.install)
    }

    @discardableResult
    func installStagedUpdateNow() -> Bool {
        guard !isBusy(), isAutoInstallEnabled() else { return false }
        return resolveStagedInstall(.install)
    }

    private func resolveStagedInstall(_ choice: SPUUserUpdateChoice) -> Bool {
        guard let reply = stagedInstallReply else { return false }
        stagedInstallReply = nil
        resolvingStagedInstall = true
        idleInstallTimer?.invalidate()
        idleInstallTimer = nil
        log.notice("sparkle_staged_install_choice choice=\(choice.rawValue)")
        reply(choice)
        return true
    }

    /// Suppress any fresh update UI opened only because a staged installer disappeared before reconnection.
    func shouldDismissUnexpectedUpdate() -> Bool { reconnectingToInstaller }

    /// Wait for Sparkle to finish processing an opt-out before letting a normal quit trigger the installer.
    func canTerminate(updater: SPUUpdater?) async -> Bool {
        guard !isAutoInstallEnabled() else { return true }
        for _ in 0..<50 {
            cancelStagedInstallIfDisabled()
            if stagedAutoInstallVersion == nil && !automaticDownloadInFlight { return true }
            if updater?.sessionInProgress != true { reconnectIfNeeded() }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        return MainActor.assumeIsolated {
            self.shouldPostponeRelaunch(version: version, installHandler: installHandler)
        }
    }

    func shouldPostponeRelaunch(version: String, installHandler: @escaping () -> Void) -> Bool {
        guard isBusy() else { return false }
        deferredRelaunchVersion = version
        deferredInstallHandler = installHandler
        availableVersion = version
        log.notice("sparkle_relaunch_deferred version=\(version, privacy: .public)")
        return true
    }

    /// Invokes a postponed Sparkle install/relaunch (or staged idle update) as soon as recording and transcription return to idle.
    @discardableResult
    func flushDeferredRelaunchIfIdle() -> Bool {
        guard !isBusy() else { return false }
        if let handler = deferredInstallHandler {
            let version = deferredRelaunchVersion ?? "unknown"
            deferredInstallHandler = nil
            deferredRelaunchVersion = nil
            log.notice("sparkle_relaunch_resumed version=\(version, privacy: .public)")
            handler()
            return true
        }
        return flushStagedAutoInstallIfIdle()
    }

    // MARK: SPUStandardUserDriverDelegate

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        let busy = MainActor.assumeIsolated { self.isBusy() }
        return immediateFocus && !busy
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString, userInitiated = state.userInitiated
        MainActor.assumeIsolated { self.willShow(version: version, handledBySparkle: handleShowingUpdate, userInitiated: userInitiated) }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { self.clear() }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { self.clear() }
    }

    func willShow(version: String, handledBySparkle: Bool, userInitiated: Bool) {
        guard !userInitiated else { return }
        availableVersion = version
        if !handledBySparkle { notify(version) }
    }

    func clear() {
        guard stagedAutoInstallVersion == nil else { return }
        availableVersion = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
    }

    // MARK: notification

    static func postNotification(version: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = L("update.available.title", AppIdentity.name, version)
            content.body = L("update.available.body")
            content.sound = .default
            center.add(UNNotificationRequest(identifier: notificationID, content: content, trigger: nil))
        }
    }

    /// Prompt after a recording has been saved, before its first transcript can finish.
    func prepareMeetingNotifications() {
        guard meetingNotificationPermission == nil else { return }
        meetingNotificationPermission = Task {
            let center = UNUserNotificationCenter.current()
            switch await center.notificationSettings().authorizationStatus {
            case .notDetermined:
                return (try? await center.requestAuthorization(options: [.alert, .sound])) == true
            case .authorized, .provisional:
                return true
            case .denied:
                return false
            @unknown default:
                return false
            }
        }
    }

    func postMeetingNotification(for url: URL) {
        let folder = url.deletingLastPathComponent().lastPathComponent
        let permission = meetingNotificationPermission
        Task {
            // Wait for a concurrent prompt. Recovery at launch can notify if permission already exists.
            _ = await permission?.value
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = L("meeting.notification.ready.title")
            content.body = L("meeting.notification.ready.body")
            content.sound = .default
            try? await center.add(UNNotificationRequest(identifier: Self.meetingNotificationPrefix + folder,
                                                        content: content, trigger: nil))
        }
    }

    func handleNotification(identifier: String, action: String) {
        guard action == UNNotificationDefaultActionIdentifier else { return }
        if identifier == Self.notificationID {
            showUpdate()
        } else if identifier.hasPrefix(Self.meetingNotificationPrefix) {
            openMeetingForNotification(String(identifier.dropFirst(Self.meetingNotificationPrefix.count)))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        let action = response.actionIdentifier
        await handleNotification(identifier: identifier, action: action)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

/// Uses the standard Sparkle UI unless Sunday Voice is reconnecting to an automatic installer.
@MainActor
final class SundayVoiceUpdateDriver: SPUStandardUserDriver {
    private let reminder: UpdateReminder
    private var handlingStagedInstall = false

    init(reminder: UpdateReminder) {
        self.reminder = reminder
        super.init(hostBundle: .main, delegate: reminder)
    }

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if state.stage == .installing, reminder.takeOverStagedInstall(version: item.displayVersionString, reply: reply) {
            handlingStagedInstall = true
        } else if reminder.shouldDismissUnexpectedUpdate() {
            reply(.dismiss)
        } else {
            super.showUpdateFound(with: item, state: state, reply: reply)
        }
    }

    override func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        guard !handlingStagedInstall else { return }
        super.showInstallingUpdate(withApplicationTerminated: terminated, retryTerminatingApplication: retryTerminatingApplication)
    }

    override func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        if handlingStagedInstall {
            acknowledgement()
        } else {
            super.showUpdateInstalledAndRelaunched(relaunched, acknowledgement: acknowledgement)
        }
    }

    override func dismissUpdateInstallation() {
        handlingStagedInstall = false
        super.dismissUpdateInstallation()
    }
}
