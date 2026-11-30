import AVFoundation
import CoreML
import Foundation
import os
import WhisperKit

/// Free local offline dictation backend powered by the already-cached `WhisperKit large-v3-turbo`
/// CoreML model in `MeetingModels` (0 MB extra download, ~179 MB app RAM on ANE).
/// Injects local AX screen terms and personal vocabulary via `DecodingOptions.promptTokens`.
public actor WhisperLocalDictation {
    public static let backendIdentifier = "whisperkit-large-v3-turbo"
    public static var allowedLanguages: [String] { SpeechLanguagePolicy.allowedLanguages }
    /// Minimum audio length (0.8 s at 16 kHz) that triggers explicit Korean/English fallback when auto-detect fails.
    public static let fallbackMinSamples = 12_800
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ca.sundayable.sunday-voice", category: "local-stt")

    public struct LocalDecodingPlan: Equatable, Sendable {
        public let language: String?
        public let detectLanguage: Bool
        public let temperatureFallbackCount: Int
        public let useVADChunking: Bool
        public let concurrentWorkerCount: Int
        public let noSpeechThreshold: Float
        public let maxNoSpeechProb: Float
    }

    /// Long-audio threshold (30 s @ 16 kHz) above which VAD chunking + 2 parallel workers engage.
    public static let vadChunkThresholdSamples = 30 * 16_000

    public nonisolated let directory: URL
    private var engine: WhisperKit?
    private var tokenizer: LocalWhisperTokenizer?
    private var loading: Task<(WhisperKit, LocalWhisperTokenizer), Error>?
    private var hasCompletedDummyWarmup = false

    public init(directory: URL) {
        self.directory = directory
    }

    public nonisolated var backendID: String { Self.backendIdentifier }
    public nonisolated var isReady: Bool { WhisperMeetingTranscriber.readyModelURL(in: directory) != nil }

    /// Loads CoreML weights and runs a 1-second silent dummy inference so the first real dictation
    /// avoids CoreML/ANE cold-start specialization lag.
    public func prewarm() async {
        guard isReady else { return }
        do {
            let (wk, _) = try await ensureLoaded()
            guard !hasCompletedDummyWarmup else { return }
            let started = ProcessInfo.processInfo.systemUptime
            let dummySamples = [Float](repeating: 0, count: 16_000)
            let lang = Self.resolveLanguage(explicitHint: nil, preferredLanguage: nil)
            let options = DecodingOptions(
                verbose: false,
                task: .transcribe,
                language: lang,
                temperature: 0,
                temperatureFallbackCount: 0,
                usePrefillPrompt: true,
                detectLanguage: false,
                skipSpecialTokens: true,
                withoutTimestamps: true,
                wordTimestamps: false,
                suppressBlank: true,
                noSpeechThreshold: 0.75,
                concurrentWorkerCount: 1,
                chunkingStrategy: ChunkingStrategy.none
            )
            _ = try? await wk.transcribe(audioArray: dummySamples, decodeOptions: options)
            hasCompletedDummyWarmup = true
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
            Self.log.info("local_prewarm_ready warmup_ms=\(elapsedMs, privacy: .public)")
        } catch {
            Self.log.notice("local_prewarm_failed err=\(String(describing: type(of: error)), privacy: .public)")
        }
    }

    public func unload() async {
        if let engine { await engine.unloadModels() }
        engine = nil
        tokenizer = nil
        hasCompletedDummyWarmup = false
    }

    /// Resolves an explicit language hint (e.g. `"en"` for Translate-to-English mode) or returns `nil`
    /// for "original / as spoken" bilingual mode so WhisperKit's restricted `{ko, en}` language detector
    /// selects Korean or English directly from the audio instead of pinning to the UI language.
    public nonisolated static func resolveExplicitLanguage(
        explicitHint: String?,
        allowed: [String] = SpeechLanguagePolicy.allowedLanguages
    ) -> String? {
        SpeechLanguagePolicy.validatedHint(explicitHint, allowed: allowed)
    }

    /// Resolves a concrete fallback language for prewarm or empty-output recovery only (never used to
    /// force-pin bilingual speech on the primary decode).
    public nonisolated static func resolveLanguage(
        explicitHint: String?,
        preferredLanguage: String?,
        allowed: [String] = SpeechLanguagePolicy.allowedLanguages
    ) -> String {
        if let hint = SpeechLanguagePolicy.validatedHint(explicitHint, allowed: allowed) {
            return hint
        }
        if let pref = SpeechLanguagePolicy.validatedHint(preferredLanguage, allowed: allowed) {
            return pref
        }
        return allowed.first ?? "ko"
    }

    /// Builds the deterministic WhisperKit decoding plan for a given 16 kHz sample length.
    /// When `language` is `nil` ("original / as spoken"), enables single-pass language detection
    /// restricted to `SpeechLanguagePolicy.allowedLanguages` via the tokenizer's `allLanguageTokens`.
    /// Audio longer than 30 s uses VAD chunking + 2 parallel workers; `temperatureFallbackCount` is 2.
    public nonisolated static func decodingPlan(sampleCount: Int, language: String?, relaxed: Bool) -> LocalDecodingPlan {
        let isLongAudio = sampleCount > vadChunkThresholdSamples
        return LocalDecodingPlan(
            language: language,
            detectLanguage: language == nil,
            temperatureFallbackCount: 2,
            useVADChunking: isLongAudio,
            concurrentWorkerCount: isLongAudio ? 2 : 1,
            noSpeechThreshold: relaxed ? 0.9 : 0.75,
            maxNoSpeechProb: relaxed ? 0.92 : 0.8
        )
    }

    /// Ordered allowed languages for explicit fallback decoding (preferred language first).
    public nonisolated static func fallbackLanguages(preferred: String?, allowed: [String] = SpeechLanguagePolicy.allowedLanguages) -> [String] {
        var ordered: [String] = []
        if let pref = SpeechLanguagePolicy.validatedHint(preferred, allowed: allowed) {
            ordered.append(pref)
        }
        for code in allowed where !ordered.contains(code) {
            ordered.append(code)
        }
        return ordered
    }

    /// Runs the primary decode and, if auto-detect mis-classifies into a disallowed language or returns
    /// empty text on substantial audio (>= 0.8 s), retries explicitly with allowed languages (ko / en)
    /// and without prompt noise so real speech is never dropped as "no speech".
    public nonisolated static func decodeWithFallback(
        audioSamplesCount: Int,
        explicitHint: String?,
        preferredLanguage: String?,
        allowed: [String] = SpeechLanguagePolicy.allowedLanguages,
        primary: () async throws -> (detected: String, text: String),
        fallback: (String) async throws -> (detected: String, text: String)
    ) async throws -> (text: String, fallbackUsed: String?, emptyReason: String?) {
        let first = try await primary()
        let firstDetected = first.detected.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstText = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLangOK = explicitHint != nil || firstDetected.isEmpty || SpeechLanguagePolicy.isAllowed(firstDetected, allowed: allowed)
        if !firstText.isEmpty && firstLangOK && SpeechLanguagePolicy.isAllowedTranscript(firstText, detectedLanguage: explicitHint ?? firstDetected, allowed: allowed) {
            return (firstText, nil, nil)
        }

        let primaryReason: String
        if !firstLangOK { primaryReason = "disallowed_detected_\(SpeechLanguagePolicy.normalize(firstDetected))" }
        else if firstText.isEmpty { primaryReason = "empty_primary" }
        else { primaryReason = "disallowed_script" }

        guard explicitHint == nil, audioSamplesCount >= fallbackMinSamples else {
            return ("", nil, primaryReason)
        }

        for lang in fallbackLanguages(preferred: preferredLanguage, allowed: allowed) {
            let attempt = try await fallback(lang)
            let candidate = attempt.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && SpeechLanguagePolicy.isAllowedTranscript(candidate, detectedLanguage: lang, allowed: allowed) {
                return (candidate, lang, nil)
            }
        }
        return ("", nil, "\(primaryReason)_after_fallback")
    }

    /// Transcribes 24 kHz mono Int16 PCM audio locally using WhisperKit + `promptTokens`.
    /// When `languageHint` is nil ("original / as spoken"), uses WhisperKit's single-pass language
    /// detector restricted strictly to `SpeechLanguagePolicy.allowedLanguages` (`ko`, `en`) via
    /// `LocalWhisperTokenizer.allLanguageTokens` — zero double-decode and never forced to the UI language.
    /// Over 30 s, enables VAD chunking with 2 concurrent workers and `temperatureFallbackCount: 2`.
    public func transcribe(pcm24kMono: Data, languageHint: String? = nil, promptTerms: [String], preferredLanguage: String? = nil) async throws -> String {
        if SpeechLanguagePolicy.isUnsupportedExplicitHint(languageHint) {
            return ""
        }
        let resolvedHint = Self.resolveExplicitLanguage(explicitHint: languageHint)
        let samples = Self.resample24kInt16To16kFloat(pcm24kMono)
        guard samples.count >= 1600 else { return "" } // < 0.1 s
        let (wk, tok) = try await ensureLoaded()
        let promptString = Self.buildPromptString(terms: promptTerms)
        let encodedPrompt = promptString.isEmpty
            ? []
            : tok.encode(text: " " + promptString).filter { $0 < tok.specialTokens.specialTokenBegin }
        let promptTokens: [Int]? = encodedPrompt.isEmpty ? nil : encodedPrompt

        func run(language: String?, tokens: [Int]?, relaxed: Bool) async throws -> (detected: String, text: String) {
            let plan = Self.decodingPlan(sampleCount: samples.count, language: language, relaxed: relaxed)
            let options = DecodingOptions(
                verbose: false,
                task: .transcribe,
                language: plan.language,
                temperature: 0,
                temperatureFallbackCount: plan.temperatureFallbackCount,
                usePrefillPrompt: true,
                detectLanguage: plan.detectLanguage,
                skipSpecialTokens: true,
                withoutTimestamps: true,
                wordTimestamps: false,
                promptTokens: tokens,
                suppressBlank: true,
                compressionRatioThreshold: 2.4,
                logProbThreshold: -1.0,
                noSpeechThreshold: plan.noSpeechThreshold,
                concurrentWorkerCount: plan.concurrentWorkerCount,
                chunkingStrategy: plan.useVADChunking ? .vad : ChunkingStrategy.none
            )
            let results = try await wk.transcribe(audioArray: samples, decodeOptions: options)
            let detected = results.first?.language ?? plan.language ?? ""
            let text = results
                .flatMap(\.segments)
                .filter { $0.noSpeechProb < plan.maxNoSpeechProb && $0.compressionRatio < 2.8 }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (detected, text)
        }

        let primary = try await run(language: resolvedHint, tokens: promptTokens, relaxed: false)
        hasCompletedDummyWarmup = true
        let primaryLang = resolvedHint ?? (primary.detected.isEmpty ? nil : primary.detected)
        let primaryText = primary.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primaryText.isEmpty && SpeechLanguagePolicy.isAllowedTranscript(primaryText, detectedLanguage: primaryLang) {
            return primaryText
        }

        // Only if a substantial recording produced empty/filtered output (e.g., prompt noise or high noSpeechProb),
        // retry without promptTokens under relaxed thresholds.
        guard samples.count >= Self.fallbackMinSamples else {
            return ""
        }
        let audioSeconds = Double(samples.count) / 16_000.0
        let relaxed = try await run(language: resolvedHint, tokens: nil, relaxed: true)
        let relaxedLang = resolvedHint ?? (relaxed.detected.isEmpty ? nil : relaxed.detected)
        let relaxedText = relaxed.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !relaxedText.isEmpty && SpeechLanguagePolicy.isAllowedTranscript(relaxedText, detectedLanguage: relaxedLang) {
            Self.log.notice("local_relaxed_recovered lang=\(relaxedLang ?? "auto", privacy: .public) audio_s=\(audioSeconds, privacy: .public)")
            return relaxedText
        }
        if resolvedHint == nil {
            for lang in Self.fallbackLanguages(preferred: preferredLanguage) where lang != relaxedLang {
                let retry = try await run(language: lang, tokens: nil, relaxed: true)
                let retryText = retry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !retryText.isEmpty && SpeechLanguagePolicy.isAllowedTranscript(retryText, detectedLanguage: lang) {
                    Self.log.notice("local_fallback_recovered lang=\(lang, privacy: .public) audio_s=\(audioSeconds, privacy: .public)")
                    return retryText
                }
            }
        }
        Self.log.notice("local_decode_empty lang=\(relaxedLang ?? resolvedHint ?? "auto", privacy: .public) audio_s=\(audioSeconds, privacy: .public)")
        return ""
    }

    private func ensureLoaded() async throws -> (WhisperKit, LocalWhisperTokenizer) {
        if let engine, let tokenizer { return (engine, tokenizer) }
        if let loading {
            let loaded = try await loading.value
            engine = loaded.0; tokenizer = loaded.1
            return loaded
        }
        let directory = self.directory
        let task = Task<(WhisperKit, LocalWhisperTokenizer), Error> {
            guard let modelURL = WhisperMeetingTranscriber.readyModelURL(in: directory) else {
                throw MeetingEngineError.modelMissing
            }
            let tokenizerDir = directory.appendingPathComponent("Tokenizer")
            let tok = try await LocalWhisperTokenizer.load(from: tokenizerDir)
            let config = WhisperKitConfig(
                model: WhisperMeetingTranscriber.modelName,
                modelFolder: modelURL.path,
                tokenizerFolder: tokenizerDir,
                computeOptions: ModelComputeOptions(
                    melCompute: .cpuAndGPU,
                    audioEncoderCompute: .cpuAndNeuralEngine,
                    textDecoderCompute: .cpuAndNeuralEngine
                ),
                verbose: false,
                logLevel: .none,
                prewarm: false,
                load: false,
                download: false
            )
            let candidate = try await OfflineOnlyWhisperKit(config)
            candidate.tokenizer = tok
            candidate.textDecoder.tokenizer = tok
            candidate.textDecoder.isModelMultilingual = true
            try await candidate.loadModels()
            candidate.tokenizer = tok
            candidate.textDecoder.tokenizer = tok
            return (candidate, tok)
        }
        self.loading = task
        defer { self.loading = nil }
        let loaded = try await task.value
        self.engine = loaded.0
        self.tokenizer = loaded.1
        return loaded
    }

    /// Anti-aliased resampler from 24 kHz mono Int16 PCM to 16 kHz mono Float32 [-1, 1] using
    /// CoreAudio's high-quality polyphase filter (`AVAudioConverter`), preventing 8-12 kHz sibilant
    /// aliasing into the 4-8 kHz consonant band. Falls back to linear interpolation only on init failure.
    public nonisolated static func resample24kInt16To16kFloat(_ pcm: Data) -> [Float] {
        let inCount = pcm.count / 2
        guard inCount > 0 else { return [] }
        let expectedOutCount = max(1, (inCount * 2) / 3)
        if let converted = resampleAntiAliased(pcm, inCount: inCount, expectedOutCount: expectedOutCount) {
            return converted
        }
        return resampleLinearFallback(pcm, inCount: inCount, outCount: expectedOutCount)
    }

    private nonisolated static func resampleAntiAliased(_ pcm: Data, inCount: Int, expectedOutCount: Int) -> [Float]? {
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let source = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(inCount)) else {
            return nil
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        source.frameLength = AVAudioFrameCount(inCount)
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, let dest = source.int16ChannelData?[0] else { return }
            memcpy(dest, base, inCount * 2)
        }
        let capacity = AVAudioFrameCount(expectedOutCount + 128)
        guard let target = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return nil }
        var provided = false
        var error: NSError?
        converter.convert(to: target, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return source
        }
        guard error == nil, target.frameLength > 0, let ptr = target.floatChannelData?[0] else { return nil }
        var out = Array(UnsafeBufferPointer(start: ptr, count: Int(target.frameLength)))
        for i in out.indices {
            if out[i] > 1.0 { out[i] = 1.0 }
            else if out[i] < -1.0 { out[i] = -1.0 }
        }
        if out.count > expectedOutCount {
            out.removeLast(out.count - expectedOutCount)
        } else if out.count < expectedOutCount {
            out.append(contentsOf: repeatElement(Float(0), count: expectedOutCount - out.count))
        }
        return out
    }

    private nonisolated static func resampleLinearFallback(_ pcm: Data, inCount: Int, outCount: Int) -> [Float] {
        let scale: Float = 1.0 / 32768.0
        var out = [Float](repeating: 0, count: outCount)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<outCount {
                let srcPos = Double(i) * 1.5
                let lo = min(inCount - 1, Int(srcPos))
                let hi = min(inCount - 1, lo + 1)
                let frac = Float(srcPos - Double(lo))
                let a = Float(samples[lo]) * scale
                let b = Float(samples[hi]) * scale
                out[i] = a + (b - a) * frac
            }
        }
        return out
    }

    /// Formats concise comma-separated terms for Whisper `promptTokens` (prevents prompt echo/leak).
    public nonisolated static func buildPromptString(terms: [String], maxTerms: Int = 24, maxChars: Int = 220) -> String {
        var seen = Set<String>()
        var picked: [String] = []
        var used = 0
        for raw in terms {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t.count <= 40, !seen.contains(t.lowercased()) else { continue }
            let cost = t.utf16.count + (picked.isEmpty ? 0 : 2)
            guard picked.count < maxTerms, used + cost <= maxChars else { break }
            seen.insert(t.lowercased())
            picked.append(t)
            used += cost
        }
        return picked.joined(separator: ", ")
    }
}

private final class OfflineOnlyWhisperKit: WhisperKit {
    override func loadTokenizerIfNeeded() async throws {
        guard tokenizer != nil else { throw MeetingEngineError.invalidModel }
    }
}

struct LocalWhisperTokenizer: WhisperTokenizer {
    let underlying: TokenizerWrapper
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    static func load(from directory: URL, allowedLanguages: [String] = SpeechLanguagePolicy.allowedLanguages) async throws -> Self {
        let tokenizer = try await AutoTokenizerWrapper.from(modelFolder: directory)
        func id(_ token: String) throws -> Int {
            guard let value = tokenizer.convertTokenToId(token) else { throw MeetingEngineError.invalidModel }
            return value
        }
        let special = try SpecialTokens(
            endToken: id("<|endoftext|>"),
            englishToken: id("<|en|>"),
            noSpeechToken: id("<|nospeech|>"),
            noTimestampsToken: id("<|notimestamps|>"),
            specialTokenBegin: id("<|endoftext|>"),
            startOfPreviousToken: id("<|startofprev|>"),
            startOfTranscriptToken: id("<|startoftranscript|>"),
            timeTokenBegin: id("<|0.00|>"),
            transcribeToken: id("<|transcribe|>"),
            translateToken: id("<|translate|>"),
            whitespaceToken: tokenizer.encode(text: " ", addSpecialTokens: false).first ?? 220
        )
        let data = try Data(contentsOf: directory.appendingPathComponent("tokenizer.json"))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let added = json["added_tokens"] as? [[String: Any]] else { throw MeetingEngineError.invalidModel }
        let languages = Self.restrictedLanguageTokenIDs(addedTokens: added, allowedLanguages: allowedLanguages)
        guard !languages.isEmpty else { throw MeetingEngineError.invalidModel }
        return Self(underlying: tokenizer, specialTokens: special, allLanguageTokens: languages)
    }

    /// Restricts WhisperKit's `LanguageLogitsFilter` strictly to allowed languages (`ko`, `en`) so
    /// single-pass language detection can never misclassify speech into `ja`/`zh` or trigger double-decode.
    static func restrictedLanguageTokenIDs(addedTokens: [[String: Any]], allowedLanguages: [String]) -> Set<Int> {
        let allowedTags = Set(allowedLanguages.map { "<|\(SpeechLanguagePolicy.normalize($0))|>" })
        return Set(addedTokens.compactMap { item -> Int? in
            guard let text = item["content"] as? String, allowedTags.contains(text) else { return nil }
            return item["id"] as? Int
        })
    }

    func encode(text: String) -> [Int] { underlying.encode(text: text) }
    func decode(tokens: [Int]) -> String { underlying.decode(tokens: tokens) }
    func convertTokenToId(_ token: String) -> Int? { underlying.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { underlying.convertIdToToken(id) }
    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        tokenIds.isEmpty ? ([], []) : ([decode(tokens: tokenIds)], [tokenIds])
    }
}
