import Foundation
import OSLog

/// On-device Free Local dictation backend powered by Cohere Transcribe 2 Nano (8-bit MLX).
/// Shares `CohereMLXRuntime.shared` with Meetings so only one MLX model resides in memory.
public actor CohereLocalDictation {
    public static let backendIdentifier = CohereModelVariant.nano8Bit.rawValue
    /// Minimum audio length (0.8 s at 16 kHz) that triggers explicit KO/EN retry if auto-detect returns empty.
    public static let fallbackMinSamples = 12_800
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ca.sundayable.sunday-voice", category: "local-stt")

    public nonisolated let store: CohereModelStore
    private let runtime: any CohereInferenceClient
    private let variant: CohereModelVariant
    private var hasWarmedUp = false

    public init(
        store: CohereModelStore = CohereModelStore(),
        runtime: any CohereInferenceClient = CohereMLXRuntime.shared,
        variant: CohereModelVariant = .nano8Bit
    ) {
        self.store = store
        self.runtime = runtime
        self.variant = variant
    }

    public nonisolated var backendID: String { variant.rawValue }
    public nonisolated var isReady: Bool {
        runtime.isSupportedHardware && store.isAvailable(variant)
    }

    public func prewarm() async {
        guard isReady, let dir = store.readyModelURL(for: variant) else { return }
        do {
            let started = ProcessInfo.processInfo.systemUptime
            _ = try await runtime.load(variant: variant, modelDirectory: dir)
            if !hasWarmedUp {
                let dummy = [Float](repeating: 0, count: 8_000)
                _ = try? await runtime.transcribe(
                    samples16k: dummy,
                    variant: variant,
                    modelDirectory: dir,
                    language: "auto",
                    transcriptMode: "clean",
                    maxTokens: 16
                )
                hasWarmedUp = true
            }
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
            Self.log.info("cohere_local_prewarm_ready warmup_ms=\(elapsedMs, privacy: .public)")
        } catch {
            Self.log.notice("cohere_local_prewarm_failed err=\(String(describing: type(of: error)), privacy: .public)")
        }
    }

    public func unload(terminateProcess: Bool = false) async {
        hasWarmedUp = false
        await runtime.unload(terminateProcess: terminateProcess)
    }

    /// Transcribes 24 kHz mono Int16 PCM using Cohere Transcribe 2 Nano (8-bit, clean mode).
    /// Note: Cohere Transcribe 2 does not accept custom vocabulary prompts; callers apply
    /// `LocalPersonalDictionary` post-processing after transcription.
    public func transcribe(
        pcm24kMono: Data,
        languageHint: String? = nil,
        preferredLanguage: String? = nil
    ) async throws -> String {
        if SpeechLanguagePolicy.isUnsupportedExplicitHint(languageHint) {
            return ""
        }
        guard runtime.isSupportedHardware else {
            throw CohereRuntimeError.unsupportedArchitecture
        }
        guard let modelDir = store.readyModelURL(for: variant) else {
            throw MeetingEngineError.modelMissing
        }
        let samples = WhisperLocalDictation.resample24kInt16To16kFloat(pcm24kMono)
        guard samples.count >= 1_600 else { return "" }

        let resolvedHint = WhisperLocalDictation.resolveExplicitLanguage(explicitHint: languageHint)
        let primaryLang = resolvedHint ?? "auto"
        let primary = try await runtime.transcribe(
            samples16k: samples,
            variant: variant,
            modelDirectory: modelDir,
            language: primaryLang,
            transcriptMode: "clean",
            maxTokens: 1024
        )
        hasWarmedUp = true
        let primaryText = primary.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primaryText.isEmpty && SpeechLanguagePolicy.isAllowedTranscript(primaryText, detectedLanguage: resolvedHint) {
            return primaryText
        }

        // Substantial audio with empty/disallowed output: retry once with explicit preferred KO/EN language.
        guard resolvedHint == nil, samples.count >= Self.fallbackMinSamples else {
            return ""
        }
        for lang in WhisperLocalDictation.fallbackLanguages(preferred: preferredLanguage) {
            let retry = try await runtime.transcribe(
                samples16k: samples,
                variant: variant,
                modelDirectory: modelDir,
                language: lang,
                transcriptMode: "clean",
                maxTokens: 1024
            )
            let retryText = retry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !retryText.isEmpty && SpeechLanguagePolicy.isAllowedTranscript(retryText, detectedLanguage: lang) {
                Self.log.notice("cohere_local_explicit_retry_recovered lang=\(lang, privacy: .public)")
                return retryText
            }
        }
        return ""
    }
}

/// Active engine selection result for Free Local Mode dictation.
public enum ActiveLocalDictationEngine: String, Equatable, Sendable {
    case cohereNano = "cohere-transcribe-2.0-nano-8bit"
    case whisperKit = "whisperkit-large-v3-turbo"
}

/// Coordinates Free Local Mode dictation between Cohere Transcribe 2 Nano (Apple Silicon fast path)
/// and WhisperKit large-v3-turbo (Intel Macs, model-missing, and automatic runtime error fallback).
public actor HybridLocalDictation {
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ca.sundayable.sunday-voice", category: "local-stt")

    public nonisolated let cohere: CohereLocalDictation
    public nonisolated let whisper: WhisperLocalDictation
    private let preferenceProvider: @Sendable () -> LocalDictationEnginePreference
    private let isAppleSilicon: Bool
    private let whisperTranscribeOverride: (@Sendable (Data, String?, [String], String?) async throws -> String)?
    private let whisperReadyOverride: (@Sendable () -> Bool)?

    public init(
        cohere: CohereLocalDictation,
        whisper: WhisperLocalDictation,
        preferenceProvider: @escaping @Sendable () -> LocalDictationEnginePreference = { .automatic },
        isAppleSilicon: Bool = CohereMLXRuntime.isCurrentArchitectureSupported,
        whisperReadyOverride: (@Sendable () -> Bool)? = nil,
        whisperTranscribeOverride: (@Sendable (Data, String?, [String], String?) async throws -> String)? = nil
    ) {
        self.cohere = cohere
        self.whisper = whisper
        self.preferenceProvider = preferenceProvider
        self.isAppleSilicon = isAppleSilicon
        self.whisperReadyOverride = whisperReadyOverride
        self.whisperTranscribeOverride = whisperTranscribeOverride
    }

    /// Pure deterministic engine selection rule (unit-tested across Apple Silicon, Intel, and model states).
    public nonisolated static func selectEngine(
        preference: LocalDictationEnginePreference,
        isAppleSilicon: Bool,
        cohereReady: Bool,
        whisperReady: Bool
    ) -> ActiveLocalDictationEngine? {
        guard isAppleSilicon else {
            return whisperReady ? .whisperKit : nil
        }
        switch preference {
        case .whisperKit:
            return whisperReady ? .whisperKit : nil
        case .automatic, .cohereNano:
            if cohereReady { return .cohereNano }
            return whisperReady ? .whisperKit : nil
        }
    }

    public nonisolated var cohereReady: Bool { cohere.isReady }
    public nonisolated var whisperReady: Bool { whisperReadyOverride?() ?? whisper.isReady }

    public nonisolated var activeEngine: ActiveLocalDictationEngine? {
        Self.selectEngine(
            preference: preferenceProvider(),
            isAppleSilicon: isAppleSilicon,
            cohereReady: cohereReady,
            whisperReady: whisperReady
        )
    }

    public nonisolated var backendID: String {
        activeEngine?.rawValue ?? WhisperLocalDictation.backendIdentifier
    }

    public nonisolated var isReady: Bool {
        activeEngine != nil
    }

    public func prewarm() async {
        switch activeEngine {
        case .cohereNano:
            await cohere.prewarm()
        case .whisperKit:
            await whisper.prewarm()
        case nil:
            break
        }
    }

    public func unload() async {
        await cohere.unload(terminateProcess: false)
        await whisper.unload()
    }

    /// Transcribes using the selected local engine, transparently falling back to WhisperKit on
    /// any Cohere runtime error or empty output on substantial audio when WhisperKit is available.
    public func transcribe(
        pcm24kMono: Data,
        languageHint: String? = nil,
        promptTerms: [String],
        preferredLanguage: String? = nil
    ) async throws -> (text: String, engineUsed: ActiveLocalDictationEngine) {
        guard let selected = activeEngine else {
            throw MeetingEngineError.modelMissing
        }
        if selected == .cohereNano {
            do {
                let text = try await cohere.transcribe(
                    pcm24kMono: pcm24kMono,
                    languageHint: languageHint,
                    preferredLanguage: preferredLanguage
                )
                let substantialAudio = pcm24kMono.count >= 38_400 // >= 0.8 s @ 24 kHz mono Int16
                if !text.isEmpty || !substantialAudio || !whisperReady {
                    return (text, .cohereNano)
                }
                Self.log.notice("local_cohere_empty_fallback_whisper bytes=\(pcm24kMono.count, privacy: .public)")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard whisperReady else { throw error }
                Self.log.notice("local_cohere_error_fallback_whisper err=\(String(describing: type(of: error)), privacy: .public)")
            }
        }

        let fallbackText: String
        if let override = whisperTranscribeOverride {
            fallbackText = try await override(pcm24kMono, languageHint, promptTerms, preferredLanguage)
        } else {
            fallbackText = try await whisper.transcribe(
                pcm24kMono: pcm24kMono,
                languageHint: languageHint,
                promptTerms: promptTerms,
                preferredLanguage: preferredLanguage
            )
        }
        return (fallbackText, .whisperKit)
    }
}
