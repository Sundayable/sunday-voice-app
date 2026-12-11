import Foundation
import DictationEngine

/// UI-only engine for the screenshot gallery and previews: never opens the mic or an event tap.
@MainActor
final class MockDictationEngine: DictationEngineProtocol {
    var state: EngineState = .idle { didSet { onStateChange?(state) } }
    var onStateChange: ((EngineState) -> Void)?
    var onLevel: LevelHandler?
    var onRecordingNotice: ((DictationNotice?) -> Void)?
    var recoveryRecords: [DictationRecoveryRecord] { [] }
    func retryTranscription(id: String) async {}
    func discardRecoveryAudio() throws {}
    var insertIntoOwnWindow: ((String) -> Bool)?
    var onDelivery: ((DeliveryRecord) -> Bool)?
    var simulatedLevel: Float = 0.3
    private var timer: Timer?
    func start(configuration: EngineConfiguration, tokens: AccessTokenProvider) throws {}
    func stop() { timer?.invalidate() }
    var autoEnterModes: Set<DictationMode> = []
    var autoEnterExtraBundleIDs: Set<String> = []
    var sendByVoiceEnabled = true
    var sendByVoicePhrases: [String] = EndPhrase.defaultSendPhrases
    var sendByVoiceAllApps = false
    var takenHotkeys: Set<String> = []
    @discardableResult
    func updateTriggers(_ triggers: [TriggerKind]) -> [TriggerKind] {
        triggers.filter {
            if case .key = $0 { return takenHotkeys.contains($0.inputKey) }
            return false
        }
    }
    func updateSoundsEnabled(_ enabled: Bool) {}
    func updateKeepTranscriptOnClipboard(_ enabled: Bool) {}
    func updateRecentContextEnabled(_ enabled: Bool) {}
    func updateAutoEnterModes(_ modes: Set<DictationMode>, extraAllowedBundleIDs: Set<String>) {
        autoEnterModes = modes
        autoEnterExtraBundleIDs = extraAllowedBundleIDs
    }
    func updateSendByVoice(enabled: Bool, phrases: [String], allowOtherApps: Bool) {
        sendByVoiceEnabled = enabled
        sendByVoicePhrases = phrases
        sendByVoiceAllApps = allowOtherApps
    }
    func clearRecentContext() {}
    /// Tests script what the next captures report (each entry is delivered once); nil = gallery demo (F18 after 0.5 s).
    var scriptedCaptures: [TriggerKind?]?
    func captureNextTrigger(timeout: TimeInterval, _ handler: @escaping (TriggerKind?) -> Void) {
        if timeout < 0.1 { return } // a cancel: drops the pending capture, reports nothing
        if var queue = scriptedCaptures {
            guard !queue.isEmpty else { return }
            let next = queue.removeFirst(); scriptedCaptures = queue
            DispatchQueue.main.async { handler(next) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { handler(.key(keyCode: 79, modifiers: 0, mode: .english)) }
    }
    func pasteLastResult() {}
    func reinstallInputTap() throws {}
    func startMicLevelCheck(_ handler: @escaping LevelHandler) {
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in handler(Float.random(in: 0...(self?.simulatedLevel ?? 0))) }
        }
    }
    func stopMicLevelCheck() { timer?.invalidate() }
}

/// The one place the real engine is chosen.
@MainActor
enum EngineFactory {
    static func make() -> DictationEngineProtocol {
        if CommandLine.arguments.contains("--gallery") || CommandLine.arguments.contains("--mock-engine") { return MockDictationEngine() }
        return DictationEngine()
    }
}
