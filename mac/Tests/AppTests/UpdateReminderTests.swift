import AppKit
import Sparkle
import UserNotifications
import XCTest
@testable import Sunday_Voice

/// Scheduled update found while the user works: remind (menu item + notification), never pop a
/// window; right after launch/idle Sparkle shows its own window and we only add the menu item.
/// When automatic background updates are enabled (default for new installs), updates download
/// silently and install on next quit/relaunch or once idle, never interrupting recording/transcription/dictation.
@MainActor
final class UpdateReminderTests: XCTestCase {
    func testBackgroundUpdateGetsNotificationAndMenuItem() {
        let reminder = UpdateReminder()
        var notified: [String] = [], seen: [String?] = []
        reminder.notify = { notified.append($0) }
        reminder.onChange = { seen.append($0) }
        reminder.willShow(version: "0.2.12", handledBySparkle: false, userInitiated: false)
        XCTAssertEqual(reminder.availableVersion, "0.2.12")
        XCTAssertEqual(notified, ["0.2.12"])
        reminder.clear()
        XCTAssertNil(reminder.availableVersion)
        XCTAssertEqual(seen, ["0.2.12", nil])
    }

    func testSparkleShownOrUserInitiatedChecksDoNotNotify() {
        let reminder = UpdateReminder()
        var notified: [String] = []
        reminder.notify = { notified.append($0) }
        reminder.willShow(version: "0.2.12", handledBySparkle: true, userInitiated: false)
        XCTAssertEqual(reminder.availableVersion, "0.2.12", "menu item still offered")
        reminder.clear()
        reminder.willShow(version: "0.2.12", handledBySparkle: true, userInitiated: true)
        XCTAssertNil(reminder.availableVersion)
        XCTAssertTrue(notified.isEmpty)
        XCTAssertTrue(reminder.supportsGentleScheduledUpdateReminders)
    }

    func testReminderStringsAreLocalizedWithVersion() {
        XCTAssertTrue(L("menu.updateAvailable", "0.2.12").contains("0.2.12"))
        XCTAssertTrue(L("menu.updateReady", "0.3.35").contains("0.3.35"))
        XCTAssertTrue(L("menu.updatedWhatsNew", "0.3.35").contains("0.3.35"))
        XCTAssertTrue(L("hud.updated", "0.3.35").contains("0.3.35"))
        XCTAssertFalse(L("hud.button.whatsNew").isEmpty)
        XCTAssertFalse(L("settings.autoUpdate.title").isEmpty)
        XCTAssertFalse(L("settings.autoUpdate.body").isEmpty)
        let title = L("update.available.title", AppIdentity.name, "0.2.12")
        XCTAssertTrue(title.hasPrefix(AppIdentity.name) && title.contains("0.2.12"))
    }

    func testMeetingNotificationRoutesOnlyTheClickedRecording() {
        let reminder = UpdateReminder()
        let folder = "2026-11-28_17-00-00_1234ABCD"
        var opened: [String] = []
        var updates = 0
        reminder.openMeetingForNotification = { opened.append($0) }
        reminder.showUpdate = { updates += 1 }
        let meetingID = UpdateReminder.meetingNotificationPrefix + folder

        reminder.handleNotification(identifier: meetingID, action: UNNotificationDismissActionIdentifier)
        reminder.handleNotification(identifier: "unrelated", action: UNNotificationDefaultActionIdentifier)
        XCTAssertTrue(opened.isEmpty)
        reminder.handleNotification(identifier: meetingID, action: UNNotificationDefaultActionIdentifier)
        reminder.handleNotification(identifier: UpdateReminder.notificationID, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(opened, [folder])
        XCTAssertEqual(updates, 1)
    }

    func testAutomaticChecksAndSilentDownloadDefaultsInInfoPlist() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUScheduledCheckInterval") as? Int, 3600)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUAutomaticallyUpdate") as? Bool, true)
    }

    func testSparkleRelaunchDefersWhileBusyAndResumesOnceIdle() {
        let reminder = UpdateReminder()
        var busy = true
        reminder.isBusy = { busy }
        var installed = false

        let postponed = reminder.shouldPostponeRelaunch(version: "0.3.31") { installed = true }
        XCTAssertTrue(postponed, "Relaunch must postpone while recording or transcribing")
        XCTAssertEqual(reminder.deferredRelaunchVersion, "0.3.31")
        XCTAssertEqual(reminder.availableVersion, "0.3.31")
        XCTAssertFalse(installed)
        XCTAssertFalse(reminder.flushDeferredRelaunchIfIdle(), "Still busy: must not relaunch")
        XCTAssertFalse(installed)

        busy = false
        XCTAssertTrue(reminder.flushDeferredRelaunchIfIdle(), "Once idle: postponed relaunch runs")
        XCTAssertTrue(installed)
        XCTAssertNil(reminder.deferredRelaunchVersion)
        XCTAssertFalse(reminder.flushDeferredRelaunchIfIdle(), "Deferred handler runs once only")
    }

    func testStagedSilentInstallRespectsBusyWindowAutoToggleAndIdleThreshold() {
        let reminder = UpdateReminder()
        var busy = true
        var windowVisible = true
        var autoEnabled = true
        var idleSeconds: TimeInterval = 10
        var installedCount = 0

        reminder.isBusy = { busy }
        reminder.hasVisibleWindow = { windowVisible }
        reminder.isAutoInstallEnabled = { autoEnabled }
        reminder.systemIdleSeconds = { idleSeconds }
        reminder.idleInstallThreshold = 300
        reminder.idleCheckInterval = 60

        reminder.stageSilentInstall(version: "0.3.35")
        XCTAssertTrue(reminder.takeOverStagedInstall(version: "0.3.35") { choice in
            XCTAssertEqual(choice, .install)
            installedCount += 1
        })
        XCTAssertEqual(reminder.stagedAutoInstallVersion, "0.3.35")
        XCTAssertEqual(reminder.availableVersion, "0.3.35")
        XCTAssertEqual(installedCount, 0)

        // Manual click while busy must still defer (0.3.31 guard).
        XCTAssertFalse(reminder.installStagedUpdateNow())
        XCTAssertEqual(installedCount, 0)

        // Idle time alone must not install while auto-install toggle is OFF.
        autoEnabled = false
        busy = false
        windowVisible = false
        idleSeconds = 600
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())
        XCTAssertEqual(installedCount, 0)

        // Visible window blocks silent relaunch even when auto-install is ON.
        autoEnabled = true
        windowVisible = true
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())
        XCTAssertEqual(installedCount, 0)

        // Active user (< threshold) blocks silent relaunch.
        windowVisible = false
        idleSeconds = 60
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())
        XCTAssertEqual(installedCount, 0)

        // All clear + idle >= threshold: silently installs once.
        idleSeconds = 305
        XCTAssertTrue(reminder.flushStagedAutoInstallIfIdle())
        XCTAssertEqual(installedCount, 1)
        reminder.finishUpdateCycle(error: nil)
        XCTAssertNil(reminder.stagedAutoInstallVersion)
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())
    }

    func testInstallStagedUpdateNowRunsImmediatelyWhenIdle() {
        let reminder = UpdateReminder()
        reminder.isBusy = { false }
        reminder.isAutoInstallEnabled = { true }
        reminder.systemIdleSeconds = { 0 }
        reminder.idleInstallThreshold = 300
        var installed = false

        reminder.stageSilentInstall(version: "0.3.35")
        XCTAssertTrue(reminder.takeOverStagedInstall(version: "0.3.35") { choice in
            XCTAssertEqual(choice, .install)
            installed = true
        })
        XCTAssertFalse(installed)
        XCTAssertTrue(reminder.installStagedUpdateNow())
        XCTAssertTrue(installed)
        reminder.finishUpdateCycle(error: nil)
        XCTAssertNil(reminder.stagedAutoInstallVersion)
    }

    func testTurningOffAutomaticUpdatesCancelsInstallerBeforeQuit() async {
        let reminder = UpdateReminder()
        var enabled = true
        var choices: [SPUUserUpdateChoice] = []
        var reconnections = 0
        reminder.isAutoInstallEnabled = { enabled }
        reminder.isBusy = { true }
        reminder.reconnectToInstaller = { reconnections += 1 }

        reminder.stageSilentInstall(version: "0.3.35")
        reminder.finishUpdateCycle(error: nil)
        XCTAssertEqual(reconnections, 1)
        XCTAssertTrue(reminder.takeOverStagedInstall(version: "0.3.35") { choices.append($0) })
        XCTAssertTrue(choices.isEmpty)

        enabled = false
        XCTAssertTrue(reminder.cancelStagedInstallIfDisabled())
        XCTAssertEqual(choices, [.skip])
        XCTAssertEqual(reminder.stagedAutoInstallVersion, "0.3.35", "Keep tracking the installer until Sparkle completes cancellation")
        XCTAssertFalse(reminder.installStagedUpdateNow())

        reminder.finishUpdateCycle(error: nil)
        let canQuit = await reminder.canTerminate(updater: nil)
        XCTAssertTrue(canQuit)
        XCTAssertNil(reminder.stagedAutoInstallVersion)
        XCTAssertEqual(choices, [.skip])
    }

    func testOptingOutDuringDownloadCancelsWhenInstallerBecomesAvailable() {
        let reminder = UpdateReminder()
        reminder.isAutoInstallEnabled = { false }
        var choices: [SPUUserUpdateChoice] = []

        reminder.stageSilentInstall(version: "0.3.35")
        reminder.finishUpdateCycle(error: nil)
        XCTAssertTrue(reminder.takeOverStagedInstall(version: "0.3.35") { choices.append($0) })
        XCTAssertEqual(choices, [.skip])
    }

    func testAppDelegateDefersUpdatesDuringRecordingTranscriptionAndDictation() {
        let engine = MockDictationEngine()
        let app = AppDelegate(engine: engine)
        app.configureUpdateReminder()
        let reminder = app.updateReminder
        reminder.isAutoInstallEnabled = { true }
        reminder.systemIdleSeconds = { 600 }
        var choices: [SPUUserUpdateChoice] = []

        app.meetings.applyPreviewState(phase: .recording)
        reminder.stageSilentInstall(version: "0.3.35")
        XCTAssertTrue(reminder.takeOverStagedInstall(version: "0.3.35") { choices.append($0) })
        XCTAssertTrue(reminder.isBusy())
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())

        app.meetings.applyPreviewState(transcription: .running(progress: 0.5, pending: 1))
        XCTAssertTrue(reminder.isBusy())
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())

        app.meetings.applyPreviewState()
        engine.state = .listening(.bilingual)
        XCTAssertTrue(reminder.isBusy())
        XCTAssertFalse(reminder.flushStagedAutoInstallIfIdle())

        engine.state = .idle
        XCTAssertFalse(reminder.isBusy())
        XCTAssertTrue(reminder.flushStagedAutoInstallIfIdle())
        XCTAssertEqual(choices, [.install])
    }

    func testAppDelegateShowsUpdatedMenuAndHUD() {
        let app = AppDelegate(engine: MockDictationEngine())
        app.status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer {
            NSStatusBar.system.removeStatusItem(app.status)
            app.hud.show(.hidden)
        }

        app.showUpdatedNotice(version: "0.3.35", onboardingCompleted: true)
        XCTAssertEqual(app.updatedItem.title, L("menu.updatedWhatsNew", "0.3.35"))
        XCTAssertFalse(app.updatedItem.isHidden)
        XCTAssertEqual(app.hud.state, .updated(version: "0.3.35"))

        app.render(.idle)
        XCTAssertEqual(app.hud.state, .updated(version: "0.3.35"))
    }

    func testDetectJustUpdatedHandlesFreshInstallUpgradeAndSameVersion() {
        let suiteName = "sv-update-detect-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Brand-new install: never shows "Updated".
        XCTAssertNil(UpdateReminder.detectJustUpdated(currentVersion: "0.3.35", currentBuild: "80", onboardingCompleted: false, defaults: defaults))
        // Same-version relaunch: never shows "Updated".
        XCTAssertNil(UpdateReminder.detectJustUpdated(currentVersion: "0.3.35", currentBuild: "80", onboardingCompleted: true, defaults: defaults))
        // Upgrade to newer build: returns new version once.
        XCTAssertEqual(UpdateReminder.detectJustUpdated(currentVersion: "0.3.36", currentBuild: "81", onboardingCompleted: true, defaults: defaults), "0.3.36")
        // Next launch on 0.3.36: cleared.
        XCTAssertNil(UpdateReminder.detectJustUpdated(currentVersion: "0.3.36", currentBuild: "81", onboardingCompleted: true, defaults: defaults))
        // Downgrade: never shows "Updated".
        XCTAssertNil(UpdateReminder.detectJustUpdated(currentVersion: "0.3.35", currentBuild: "80", onboardingCompleted: true, defaults: defaults))
    }

    func testDetectJustUpdatedRecognizesUpgradeFromPre0335Install() {
        let suiteName = "sv-update-legacy-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: "SUHasLaunchedBefore")
        XCTAssertEqual(UpdateReminder.detectJustUpdated(currentVersion: "0.3.35", currentBuild: "80", onboardingCompleted: true, defaults: defaults), "0.3.35")
        XCTAssertNil(UpdateReminder.detectJustUpdated(currentVersion: "0.3.35", currentBuild: "80", onboardingCompleted: true, defaults: defaults))
    }

    func testWhatsNewURLTargetsPublicUpdatesPage() {
        let home = URL(string: "https://voice.sundayable.com")!
        XCTAssertEqual(
            UpdateReminder.whatsNewURL(version: "0.3.49", languageCode: "en", webHome: home).absoluteString,
            "https://voice.sundayable.com/updates#v0.3.49"
        )
        XCTAssertEqual(
            UpdateReminder.whatsNewURL(version: "0.3.49", languageCode: "ko", webHome: home).absoluteString,
            "https://voice.sundayable.com/ko/updates#v0.3.49"
        )
        XCTAssertEqual(
            UpdateReminder.whatsNewURL(version: "v0.3.50", languageCode: "en", webHome: home).absoluteString,
            "https://voice.sundayable.com/updates#v0.3.50"
        )
        XCTAssertEqual(
            UpdateReminder.whatsNewURL(version: "   ", languageCode: "en", webHome: home).absoluteString,
            "https://voice.sundayable.com/updates"
        )
        XCTAssertEqual(
            UpdateReminder.whatsNewURL(version: "", languageCode: "ko", webHome: home).absoluteString,
            "https://voice.sundayable.com/ko/updates"
        )
    }

    func testRuntimeActivityMarkerWritesAndClearsCleanly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sv-activity-\(UUID().uuidString)/runtime-activity.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        RuntimeActivityMarker.update(activeKind: "meeting_recording", url: url, pid: 12345)
        let data = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(RuntimeActivityMarker.Status.self, from: data)
        XCTAssertEqual(decoded.pid, 12345)
        XCTAssertTrue(decoded.active)
        XCTAssertEqual(decoded.kind, "meeting_recording")

        RuntimeActivityMarker.update(activeKind: nil, url: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testUpdateVersionCheckDetectsOutdatedMacReleases() throws {
        XCTAssertTrue(UpdateVersionCheck.isBehind(currentVersion: "0.3.43", currentBuild: "88", latestVersion: "0.3.49", latestBuild: "94"))
        XCTAssertTrue(UpdateVersionCheck.isBehind(currentVersion: "0.3.49", currentBuild: "93", latestVersion: "0.3.49", latestBuild: "94"))
        XCTAssertFalse(UpdateVersionCheck.isBehind(currentVersion: "0.3.49", currentBuild: "94", latestVersion: "0.3.49", latestBuild: "94"))
        XCTAssertFalse(UpdateVersionCheck.isBehind(currentVersion: "0.3.52", currentBuild: "97", latestVersion: "0.3.49", latestBuild: "94"))

        let json = """
        {
          "mac": {
            "stable": { "version": "0.3.49", "build": "94" },
            "beta": { "version": "0.3.52", "build": "97" },
            "minRecommendedVersion": "0.3.49",
            "minRecommendedBuild": "94"
          }
        }
        """.data(using: .utf8)!

        let outdated = try XCTUnwrap(UpdateVersionCheck.parseVersionResponse(json, channel: "stable", currentVersion: "0.3.43", currentBuild: "88"))
        XCTAssertEqual(outdated, ServerVersionInfo(version: "0.3.49", build: "94", recommended: true))
        XCTAssertNil(UpdateVersionCheck.parseVersionResponse(json, channel: "stable", currentVersion: "0.3.49", currentBuild: "94"))
        let betaOutdated = try XCTUnwrap(UpdateVersionCheck.parseVersionResponse(json, channel: "beta", currentVersion: "0.3.49", currentBuild: "94"))
        XCTAssertEqual(betaOutdated, ServerVersionInfo(version: "0.3.52", build: "97", recommended: false))
    }

    func testFloatingUpdateBannerRateLimitAndHUDState() {
        let suiteName = "sv-update-banner-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(UpdateReminder.shouldShowFloatingBanner(for: "0.3.53", now: t0, defaults: defaults))
        UpdateReminder.recordFloatingBannerShown(for: "0.3.53", now: t0, defaults: defaults)
        XCTAssertFalse(UpdateReminder.shouldShowFloatingBanner(for: "0.3.53", now: t0.addingTimeInterval(3600), defaults: defaults))
        XCTAssertTrue(UpdateReminder.shouldShowFloatingBanner(for: "0.3.53", now: t0.addingTimeInterval(25 * 3600), defaults: defaults))
        XCTAssertTrue(UpdateReminder.shouldShowFloatingBanner(for: "0.3.54", now: t0.addingTimeInterval(60), defaults: defaults))

        let state = HUDState.updateAvailable(version: "0.3.53", ready: false)
        XCTAssertTrue(state.isPersistentNotice)
        XCTAssertTrue(state.hasButtons)
    }

    func testUpdateBannerStringsLocalizedWithoutEmDashes() {
        let keysWithVersion = ["hud.updateAvailable", "hud.updateReady", "update.banner.title", "update.banner.readyTitle"]
        let plainKeys = ["hud.button.updateNow", "hud.button.restartUpdate", "hud.button.later", "update.banner.badge", "update.banner.body", "update.banner.readyBody"]
        let original = UILanguage.choice
        defer { UILanguage.choice = original }
        for lang in ["en", "ko"] {
            UILanguage.choice = lang
            for key in keysWithVersion {
                let text = L(key, "0.3.53")
                XCTAssertTrue(text.contains("0.3.53"), "\(key) (\(lang)) missing version: \(text)")
                XCTAssertFalse(text.contains("\u{2014}"), "\(key) (\(lang)) contains em dash: \(text)")
            }
            for key in plainKeys {
                let text = L(key)
                XCTAssertFalse(text.isEmpty || text == key, "\(key) (\(lang)) missing localization")
                XCTAssertFalse(text.contains("\u{2014}"), "\(key) (\(lang)) contains em dash: \(text)")
            }
        }
    }
}
