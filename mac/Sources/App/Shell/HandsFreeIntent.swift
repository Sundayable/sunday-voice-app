import AppKit
import AppIntents
import Combine
import Foundation
import DictationEngine

/// Feature availability and public action constants for Phase 1 hands-free dictation
/// via Apple Vocal Shortcuts (macOS 15+ on Apple Silicon; hidden on macOS 14 and Intel Macs).
enum HandsFreeSupport {
    static let suggestedPhrases: [String] = ["Hey Sunday", "헤이 선데이"]

    static var currentIsAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// Apple Vocal Shortcuts requires macOS Sequoia 15+ on Apple Silicon.
    static func isAvailable(
        majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        isAppleSilicon: Bool = Self.currentIsAppleSilicon
    ) -> Bool {
        isAppleSilicon && majorVersion >= 15
    }

    /// Public URL action that starts hands-free dictation at the current cursor (no personal targets).
    static var cursorWakeURL: URL {
        URL(string: "\(AppIdentity.urlScheme)://wake/cursor")!
    }

    static var cursorWakeURLString: String {
        cursorWakeURL.absoluteString
    }

    /// A customized Shortcut can include the phrase it recognizes, since macOS sends only the action URL.
    static func configuredWakePhrase(in url: URL) -> String? {
        guard isCursorWakeURL(url) else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "phrase" })?.value
    }

    /// Returns true if the URL targets the public cursor hands-free action (`<scheme>://wake/cursor`).
    static func isCursorWakeURL(_ url: URL) -> Bool {
        guard url.host?.lowercased() == "wake" else { return false }
        return url.path.lowercased() == "/cursor"
    }
}

/// One-click installer & live detector for the bundled Apple-signed macOS Shortcut.
/// Apple Vocal Shortcuts only lists shortcuts that exist in the user's Shortcuts app (not raw AppIntents),
/// so bundling an Apple-signed `.shortcut` lets users add it in one click with zero manual setup.
enum HandsFreeShortcutInstaller {
    static let englishShortcutName = "Start Sunday Voice"
    static let koreanShortcutName = "Sunday Voice 받아쓰기 시작"
    /// Pure-ASCII resource name inside the `.app` bundle so third-party zip extractors (e.g. Bandizip /
    /// The Unarchiver) never corrupt `_CodeSignature/CodeResources` via CP949/NFD filename re-encoding.
    /// `openOneClickInstaller` still copies it to `koreanShortcutName + ".shortcut"` before opening Shortcuts.
    static let koreanBundledResourceName = "StartSundayVoice-ko"
    static let knownShortcutNames: [String] = [koreanShortcutName, englishShortcutName]

    static func preferredShortcutName(isKorean: Bool = UILanguage.isKorean) -> String {
        isKorean ? koreanShortcutName : englishShortcutName
    }

    /// Locates the bundled Apple-signed `.shortcut` file inside the app bundle.
    static func bundledShortcutURL(isKorean: Bool = UILanguage.isKorean, bundle: Bundle = .main) -> URL? {
        let candidates = isKorean
            ? [koreanBundledResourceName, koreanShortcutName, englishShortcutName]
            : [englishShortcutName, koreanBundledResourceName, koreanShortcutName]
        for name in candidates {
            if let url = bundle.url(forResource: name, withExtension: "shortcut") {
                return url
            }
            if let url = bundle.url(forResource: name, withExtension: "shortcut", subdirectory: "Shortcuts") {
                return url
            }
        }
        return nil
    }

    /// Opens the bundled signed `.shortcut` file in macOS Shortcuts so the user sees the native
    /// one-click "Add Shortcut / 단축어 추가" confirmation sheet.
    @discardableResult
    static func openOneClickInstaller(isKorean: Bool = UILanguage.isKorean, bundle: Bundle = .main) -> Bool {
        guard let source = bundledShortcutURL(isKorean: isKorean, bundle: bundle) else { return false }
        let fileName = "\(preferredShortcutName(isKorean: isKorean)).shortcut"
        let destDir = FileManager.default.temporaryDirectory.appendingPathComponent("sunday-voice-shortcut", isDirectory: true)
        let dest = destDir.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: source, to: dest)
            return NSWorkspace.shared.open(dest)
        } catch {
            return NSWorkspace.shared.open(source)
        }
    }

    static func openInstalledDefaultEditor() {
        Task { @MainActor in
            let names = await installedNames()
            let preferred = preferredShortcutName()
            let installed = ([preferred] + knownShortcutNames).first { expected in
                names.contains { $0.precomposedStringWithCanonicalMapping == expected.precomposedStringWithCanonicalMapping }
            }
            if let installed { openEditor(named: installed) }
        }
    }

    static func openEditor(named name: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = ["view", name]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// Pure parser for `/usr/bin/shortcuts list` stdout.
    static func matchesInstalledShortcutList(_ output: String) -> Bool {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for line in lines {
            let lower = line.lowercased()
            if lower == englishShortcutName.lowercased() || line == koreanShortcutName {
                return true
            }
            if lower.contains("sunday voice") && (lower.contains("start") || lower.contains("dictat") || line.contains("받아쓰기")) {
                return true
            }
        }
        return false
    }

    /// Checks off-main-thread whether the ready-made Sunday Voice shortcut is already added to macOS Shortcuts.
    static func checkInstalled() async -> Bool {
        matchesInstalledShortcutList(await installedNames().joined(separator: "\n"))
    }

    private static func installedNames() async -> [String] {
        await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            proc.arguments = ["list"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return [] }
                return text.split(whereSeparator: \.isNewline).map(String.init)
            } catch {
                return []
            }
        }.value
    }
}

/// Coordinates public cursor hands-free triggers (App Intent, `<scheme>://wake/cursor`, and Settings "Test it")
/// without any hard-coded personal targets.
@MainActor
final class HandsFreeCursorBridge: ObservableObject {
    static let shared = HandsFreeCursorBridge()

    enum LivePhase: Equatable {
        case idle
        case listening
        case processing
        case succeeded
        case failed(String)
    }

    @Published private(set) var lastTriggeredAt: Date?
    @Published private(set) var lastTriggerSource: String?
    @Published var isShortcutInstalled = false
    @Published var isTestArmed = false
    @Published var testTranscript = ""
    @Published var livePhase: LivePhase = .idle
    @Published var liveLevel: Float = 0

    /// Wired by `AppDelegate` to start/stop cursor dictation on the live `WakeController`.
    var onTrigger: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onTestCommand: ((HandsFreeCommand) -> Void)?

    func trigger(source: String) {
        recordTrigger(source: source)
        onTrigger?(source)
    }

    func test(_ command: HandsFreeCommand) {
        resetTest()
        isTestArmed = true
        onTestCommand?(command)
    }

    func stopIfActive() {
        onStop?()
    }

    func recordTrigger(source: String) {
        lastTriggeredAt = Date()
        lastTriggerSource = source
    }

    func reportFailure(_ message: String) {
        livePhase = .failed(message)
        liveLevel = 0
    }

    func syncEngineState(_ state: EngineState) {
        guard isTestArmed else { return }
        switch state {
        case .preparing, .listening:
            livePhase = .listening
        case .processing:
            livePhase = .processing
            liveLevel = 0
        case .pasted:
            if !testTranscript.isEmpty {
                livePhase = .succeeded
            }
            liveLevel = 0
        case .failed(let err):
            livePhase = .failed(AppDelegate.message(err))
            liveLevel = 0
        case .idle, .connecting, .held:
            if case .listening = livePhase { livePhase = testTranscript.isEmpty ? .idle : .succeeded }
            if case .processing = livePhase { livePhase = testTranscript.isEmpty ? .idle : .succeeded }
            liveLevel = 0
        }
    }

    func receiveTestText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if testTranscript.isEmpty {
            testTranscript = trimmed
        } else {
            let sep = (testTranscript.hasSuffix(" ") || testTranscript.hasSuffix("\n")) ? "" : " "
            testTranscript += sep + trimmed
        }
        livePhase = .succeeded
        liveLevel = 0
    }

    func resetTest() {
        testTranscript = ""
        lastTriggeredAt = nil
        lastTriggerSource = nil
        livePhase = .idle
        liveLevel = 0
    }
}

/// Public App Intent exposed to macOS Shortcuts and Siri.
/// Starts hands-free dictation at the current cursor without stealing app focus or using personal targets.
struct StartDictationIntent: AppIntent {
    static var title: LocalizedStringResource = "Sunday Voice: Start Dictation"
    static var description = IntentDescription(
        "Start hands-free dictation at your current cursor with Sunday Voice."
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        HandsFreeCursorBridge.shared.trigger(source: "app_intent")
        return .result()
    }
}

/// Exposes the public "Start Dictation" action to macOS Shortcuts & Siri.
struct SundayVoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartDictationIntent(),
            phrases: [
                "Start dictation with \(.applicationName)",
                "Dictate with \(.applicationName)",
            ],
            shortTitle: "Start Dictation",
            systemImageName: "mic.fill"
        )
    }
}
