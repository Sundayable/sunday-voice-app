import DictationEngine
import Foundation
import LocalMeetingEngine

/// Connects `DictationEngine`'s pluggable `LocalDictationTranscriber` protocol (and its
/// `LocalStreamingChunker` / `LocalStreamingSession`) to `HybridLocalDictation`:
/// - Apple Silicon: Cohere Transcribe 2 Nano (8-bit MLX via shared `CohereMLXRuntime.shared`) when downloaded & enabled
/// - Fallback (Intel Macs, model-missing, or runtime errors): `WhisperLocalDictation` (`WhisperKit large-v3-turbo`)
final class LocalDictationBridge: LocalDictationTranscriber {
    private let hybrid: HybridLocalDictation

    init(
        modelsDirectory: URL = LocalDictationBridge.defaultModelsDirectory(),
        cohereDirectory: URL = CohereModelStore.defaultRootDirectory,
        runtime: any CohereInferenceClient = CohereMLXRuntime.shared,
        preferenceProvider: @escaping @Sendable () -> LocalDictationEnginePreference = {
            let raw = UserDefaults.standard.string(forKey: "localDictationEngine") ?? LocalDictationEnginePreference.automatic.rawValue
            return LocalDictationEnginePreference(rawValue: raw) ?? .automatic
        }
    ) {
        let cohere = CohereLocalDictation(
            store: CohereModelStore(rootDirectory: cohereDirectory),
            runtime: runtime,
            variant: .nano8Bit
        )
        let whisper = WhisperLocalDictation(directory: modelsDirectory)
        self.hybrid = HybridLocalDictation(
            cohere: cohere,
            whisper: whisper,
            preferenceProvider: preferenceProvider
        )
    }

    static func defaultModelsDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let folder = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "SundayVoice.dev" : "SundayVoice"
        return support.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("MeetingModels", isDirectory: true)
    }

    var backendID: String { hybrid.backendID }
    var isReady: Bool { hybrid.isReady }
    var cohereReady: Bool { hybrid.cohereReady }
    var whisperReady: Bool { hybrid.whisperReady }

    func transcribe(pcm24kMono: Data, mode: DictationMode, promptTerms: [String]) async throws -> String {
        let saved = UserDefaults.standard.string(forKey: "uiLanguage")
        let preferred: String
        if saved == "ko" { preferred = "ko" }
        else if saved == "en" { preferred = "en" }
        else { preferred = (Locale.preferredLanguages.first ?? "").hasPrefix("ko") ? "ko" : "en" }
        let hint: String? = mode == .english ? "en" : nil
        let outcome = try await hybrid.transcribe(
            pcm24kMono: pcm24kMono,
            languageHint: hint,
            promptTerms: promptTerms,
            preferredLanguage: preferred
        )
        return outcome.text
    }

    func prewarm() async {
        await hybrid.prewarm()
    }

    func unload() async {
        await hybrid.unload()
    }
}
