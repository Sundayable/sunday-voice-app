import XCTest
import DictationEngine
@testable import Sunday_Voice

@MainActor
final class HandsFreeTests: XCTestCase {
    func testHandsFreeAvailabilityRequiresMacOS15AndAppleSilicon() {
        XCTAssertFalse(HandsFreeSupport.isAvailable(majorVersion: 14, isAppleSilicon: true), "macOS 14 must hide Hands-free")
        XCTAssertFalse(HandsFreeSupport.isAvailable(majorVersion: 14, isAppleSilicon: false), "macOS 14 Intel must hide Hands-free")
        XCTAssertFalse(HandsFreeSupport.isAvailable(majorVersion: 15, isAppleSilicon: false), "Intel macOS 15 must hide Hands-free")
        XCTAssertTrue(HandsFreeSupport.isAvailable(majorVersion: 15, isAppleSilicon: true), "macOS 15 Apple Silicon shows Hands-free")
        XCTAssertTrue(HandsFreeSupport.isAvailable(majorVersion: 26, isAppleSilicon: true), "macOS 26+ Apple Silicon shows Hands-free")
    }

    func testSettingsSidebarHidesHandsFreeOnMacOS14AndShowsOnMacOS15AppleSilicon() {
        let hidden = SettingsView.Pane.visibleCases(handsFreeAvailable: false)
        XCTAssertFalse(hidden.contains(.handsFree))
        XCTAssertTrue(hidden.contains(.keys))

        let shown = SettingsView.Pane.visibleCases(handsFreeAvailable: true)
        XCTAssertTrue(shown.contains(.handsFree))
        if let keysIdx = shown.firstIndex(of: .keys), let hfIdx = shown.firstIndex(of: .handsFree) {
            XCTAssertEqual(hfIdx, keysIdx + 1)
        } else {
            XCTFail("Expected both .keys and .handsFree in visibleCases")
        }
    }

    func testCursorWakeURLMatchesPublicActionOnly() throws {
        let cursor = HandsFreeSupport.cursorWakeURL
        XCTAssertEqual(cursor.host, "wake")
        XCTAssertEqual(cursor.lastPathComponent, "cursor")
        XCTAssertTrue(HandsFreeSupport.isCursorWakeURL(cursor))
        XCTAssertTrue(HandsFreeSupport.isCursorWakeURL(try XCTUnwrap(URL(string: "ca.sundayable.sunday-voice://wake/CURSOR"))))
        XCTAssertFalse(HandsFreeSupport.isCursorWakeURL(try XCTUnwrap(URL(string: "ca.sundayable.sunday-voice://wake/other"))))
        XCTAssertFalse(HandsFreeSupport.isCursorWakeURL(try XCTUnwrap(URL(string: "ca.sundayable.sunday-voice://auth/cursor"))))
    }

    func testVocalShortcutsDeepLinkAndSuggestedPhrases() {
        XCTAssertEqual(
            SettingsLink.vocalShortcuts(majorVersion: 15).absoluteString,
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?AdaptiveVoiceShortcuts"
        )
        XCTAssertEqual(HandsFreeSupport.suggestedPhrases, ["Hey Sunday", "헤이 선데이"])
    }

    func testBundledSignedShortcutsAndGuideScreenshotsExistInAppBundle() {
        XCTAssertNotNil(HandsFreeShortcutInstaller.bundledShortcutURL(isKorean: false), "EN signed .shortcut must be bundled")
        XCTAssertNotNil(HandsFreeShortcutInstaller.bundledShortcutURL(isKorean: true), "KO signed .shortcut must be bundled")
        for step in 1...3 {
            for lang in ["ko", "en"] {
                let name = "hf-step\(step)-\(lang)"
                let url = Bundle.main.url(forResource: name, withExtension: "png") ??
                    Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "HandsFreeGuide")
                XCTAssertNotNil(url, "Missing bundled guide screenshot \(name).png")
            }
        }
    }

    func testCustomWakePhraseComesOnlyFromCursorShortcut() throws {
        let action = try XCTUnwrap(URL(string: "ca.sundayable.sunday-voice://wake/cursor?phrase=Hello%20Mac"))
        XCTAssertEqual(HandsFreeSupport.configuredWakePhrase(in: action), "Hello Mac")
        XCTAssertNil(HandsFreeSupport.configuredWakePhrase(in: HandsFreeSupport.cursorWakeURL))
        let other = try XCTUnwrap(URL(string: "ca.sundayable.sunday-voice://wake/other?phrase=Hello%20Mac"))
        XCTAssertNil(HandsFreeSupport.configuredWakePhrase(in: other))
    }

    func testCursorRestoresOnlyTransientShortcutFocus() {
        XCTAssertTrue(WakeController.shouldRestoreCursorApp(frontmost: "com.apple.WorkflowKit.ShortcutsViewService",
                                                            recentOwnActivation: false, isTest: false))
        XCTAssertTrue(WakeController.shouldRestoreCursorApp(frontmost: AppIdentity.bundleID,
                                                            recentOwnActivation: true, isTest: false))
        XCTAssertFalse(WakeController.shouldRestoreCursorApp(frontmost: "com.example.editor",
                                                             recentOwnActivation: true, isTest: false))
        XCTAssertFalse(WakeController.shouldRestoreCursorApp(frontmost: AppIdentity.bundleID,
                                                             recentOwnActivation: false, isTest: false))
        XCTAssertFalse(WakeController.shouldRestoreCursorApp(frontmost: AppIdentity.bundleID,
                                                             recentOwnActivation: true, isTest: true))
    }

    func testCustomCommandsKeepTargetsLocalAndRoundTrip() throws {
        let scope = "handsfree-commands-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: scope))
        defer { defaults.removePersistentDomain(forName: scope) }

        let link = try XCTUnwrap(URL(string: "examplechat://room/private"))
        let command = try XCTUnwrap(HandsFreeCommand(destination: .link, bundleID: "com.example.chat", link: link,
                                                     wakePhrase: " Hi there ", endWord: " Finish now "))
        XCTAssertEqual(command.wakePhrase, "Hi there")
        XCTAssertEqual(command.endWord, "Finish now")
        XCTAssertEqual(HandsFreeCommand.id(in: command.actionURL), command.id)
        XCTAssertFalse(command.actionURL.absoluteString.contains("private"))
        XCTAssertFalse(command.actionURL.absoluteString.contains("Hi there"))
        XCTAssertNil(HandsFreeCommand.id(in: HandsFreeSupport.cursorWakeURL))
        let nestedCursor = try XCTUnwrap(URL(string: "\(AppIdentity.urlScheme)://wake/command/cursor"))
        XCTAssertFalse(HandsFreeSupport.isCursorWakeURL(nestedCursor))
        XCTAssertNil(HandsFreeCommand(destination: .link, bundleID: "com.example.chat",
                                      link: URL(string: "file:///tmp/test"), wakePhrase: "Hi", endWord: "Done"))
        XCTAssertNil(HandsFreeCommand(destination: .app, bundleID: AppIdentity.bundleID, link: nil,
                                      wakePhrase: "Hi", endWord: "Done"))

        try HandsFreeCommandStore.save([command], defaults: defaults)
        XCTAssertEqual(HandsFreeCommandStore.load(defaults: defaults), [command])
        let data = try HandsFreeShortcutSigner.workflow(for: command.actionURL)
        let workflow = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let actions = try XCTUnwrap(workflow["WFWorkflowActions"] as? [[String: Any]])
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?["WFWorkflowActionIdentifier"] as? String, "is.workflow.actions.openurl")
        let input = actions.first?["WFWorkflowActionParameters"] as? [String: String]
        XCTAssertEqual(input?["WFInput"], command.actionURL.absoluteString)
    }

    func testShortcutListMatcherDetectsKoreanAndEnglishNames() {
        XCTAssertTrue(HandsFreeShortcutInstaller.matchesInstalledShortcutList("Morning Routine\nStart Sunday Voice\nNotes"))
        XCTAssertTrue(HandsFreeShortcutInstaller.matchesInstalledShortcutList("Sunday Voice 받아쓰기 시작\nOther"))
        XCTAssertTrue(HandsFreeShortcutInstaller.matchesInstalledShortcutList("Sunday Voice: Start Dictation"))
        XCTAssertFalse(HandsFreeShortcutInstaller.matchesInstalledShortcutList("Polished!\nWeather\nTimer"))
    }

    func testBundledKoreanShortcutResourceUsesPureAsciiFilename() throws {
        let url = try XCTUnwrap(HandsFreeShortcutInstaller.bundledShortcutURL(isKorean: true))
        XCTAssertTrue(url.lastPathComponent.allSatisfy(\.isASCII), "Non-ASCII bundled resource breaks third-party unzip signatures: \(url.lastPathComponent)")
        XCTAssertEqual(HandsFreeShortcutInstaller.preferredShortcutName(isKorean: true), "Sunday Voice 받아쓰기 시작")
    }

    func testHandsFreeBridgeRecordsTriggersLivePhaseAndTestTranscript() {
        let bridge = HandsFreeCursorBridge()
        bridge.isTestArmed = true
        var sources: [String] = []
        bridge.onTrigger = { sources.append($0) }

        bridge.trigger(source: "url")
        XCTAssertEqual(sources, ["url"])
        XCTAssertEqual(bridge.lastTriggerSource, "url")
        XCTAssertNotNil(bridge.lastTriggeredAt)

        bridge.syncEngineState(.listening(.bilingual))
        XCTAssertEqual(bridge.livePhase, .listening)
        bridge.syncEngineState(.processing(.bilingual))
        XCTAssertEqual(bridge.livePhase, .processing)

        bridge.receiveTestText("안녕하세요")
        bridge.receiveTestText("테스트입니다")
        XCTAssertEqual(bridge.testTranscript, "안녕하세요 테스트입니다")
        XCTAssertEqual(bridge.livePhase, .succeeded)

        bridge.reportFailure("권한 필요")
        XCTAssertEqual(bridge.livePhase, .failed("권한 필요"))

        bridge.resetTest()
        XCTAssertTrue(bridge.testTranscript.isEmpty)
        XCTAssertNil(bridge.lastTriggeredAt)
        XCTAssertNil(bridge.lastTriggerSource)
        XCTAssertEqual(bridge.livePhase, .idle)
    }

    func testAnonymousStatsFirstLaunchRespectsOptInGateAndSendsOnce() async throws {
        let stats = AnonymousStats()
        var enabled = false
        var sentFirstLaunch = false
        var requests: [URLRequest] = []
        stats.baseURL = { URL(string: "https://voice.sundayable.com") }
        stats.isEnabled = { enabled }
        stats.installID = { "00000000-0000-4000-8000-000000000001" }
        stats.hasSentFirstLaunch = { sentFirstLaunch }
        stats.markFirstLaunchSent = { sentFirstLaunch = true }
        stats.sendRequest = { req in
            await MainActor.run { requests.append(req) }
        }

        stats.recordFirstLaunchIfNeeded(localMode: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(sentFirstLaunch)

        enabled = true
        stats.recordFirstLaunchIfNeeded(localMode: true)
        stats.recordFirstLaunchIfNeeded(localMode: true)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(requests.count, 1)
        let body = try XCTUnwrap(requests.first?.httpBody)
        let decoded = try JSONDecoder().decode(AnonymousStatsPayload.self, from: body)
        XCTAssertEqual(decoded.first_launch, true)
        XCTAssertEqual(decoded.mode, "local")
        XCTAssertNil(decoded.dictation_count)
    }

    func testHandsFreeLocalizationsExistInEnglishAndKorean() {
        let original = UILanguage.choice
        defer { UILanguage.choice = original }
        let keys = [
            "badge.advancedOptional",
            "settings.handsFree",
            "handsfree.title",
            "handsfree.advancedNote",
            "handsfree.addShortcutButton",
            "handsfree.openSettings",
            "handsfree.test.button",
            "handsfree.troubleshoot.title",
            "handsfree.onboarding.title",
        ]
        for lang in ["en", "ko"] {
            UILanguage.choice = lang
            for key in keys {
                let value = L(key)
                XCTAssertNotEqual(value, key, "Missing localization for \(key) in \(lang)")
                XCTAssertFalse(value.isEmpty)
            }
        }
    }
}
