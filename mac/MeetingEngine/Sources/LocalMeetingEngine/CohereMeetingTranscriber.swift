import Foundation
import OSLog
import SpeakerKit

/// Active post-meeting engine resolution result.
public enum ResolvedMeetingEngine: String, Equatable, Sendable {
    case whisperKit = "whisperkit-large-v3-turbo"
    case cohereNano = "cohere-transcribe-2.0-nano-8bit"
    case cohere2B = "cohere-transcribe-2.0-8bit"

    public var cohereVariant: CohereModelVariant? {
        switch self {
        case .whisperKit: return nil
        case .cohereNano: return .nano8Bit
        case .cohere2B: return .full2B8Bit
        }
    }
}

/// Opt-in Apple Silicon meeting transcriber powered by Cohere Transcribe 2 (Nano 8-bit or 2B 8-bit)
/// paired with SpeakerKit diarization. Shares `CohereMLXRuntime.shared` with Free Local dictation.
actor CohereMeetingTranscriber: MeetingTranscribing {
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ca.sundayable.sunday-voice", category: "meetings")
    nonisolated let whisperDirectory: URL
    nonisolated let cohereStore: CohereModelStore
    private let runtime: any CohereInferenceClient
    private let downloader: CohereModelDownloader
    private let variantProvider: @Sendable () -> CohereModelVariant
    private var speakers: SpeakerKit?
    private var lastLoadedVariant: CohereModelVariant?

    init(
        whisperDirectory: URL,
        cohereStore: CohereModelStore = CohereModelStore(),
        runtime: any CohereInferenceClient = CohereMLXRuntime.shared,
        downloader: CohereModelDownloader? = nil,
        variantProvider: @escaping @Sendable () -> CohereModelVariant = { .nano8Bit }
    ) {
        self.whisperDirectory = whisperDirectory
        self.cohereStore = cohereStore
        self.runtime = runtime
        self.downloader = downloader ?? CohereModelDownloader(store: cohereStore)
        self.variantProvider = variantProvider
    }

    nonisolated var effectivePostMeetingVariant: CohereModelVariant {
        let requested = variantProvider()
        if requested == .full2B8Bit && cohereStore.isAvailable(.full2B8Bit) {
            return .full2B8Bit
        }
        return .nano8Bit
    }

    nonisolated var speechModelName: String { effectivePostMeetingVariant.rawValue }
    nonisolated var speakerModelName: String { "\(WhisperMeetingTranscriber.speakerRepository) (pyannote segmentation + embedding, VBx clustering)" }

    nonisolated var assetsAvailable: Bool {
        guard runtime.isSupportedHardware else { return false }
        let requested = variantProvider()
        return cohereStore.isAvailable(requested) || cohereStore.isAvailable(.nano8Bit)
    }

    nonisolated var speakerAssetsAvailable: Bool {
        WhisperMeetingTranscriber.readySpeakerFolder(in: whisperDirectory) != nil
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard runtime.isSupportedHardware else {
            throw CohereModelDownloadError.unsupportedArchitecture
        }
        try MeetingSessionStore.privateDirectory(whisperDirectory)
        progress(0)
        let requested = variantProvider()
        // Always ensure Nano 8-bit is present for fast/live work; also download 2B 8-bit if requested.
        if requested == .full2B8Bit {
            if !cohereStore.isAvailable(.nano8Bit) {
                _ = try await downloader.download(variant: .nano8Bit) { p in progress(min(0.20, p * 0.20)) }
            }
            _ = try await downloader.download(variant: .full2B8Bit) { p in progress(0.20 + min(0.70, p * 0.70)) }
        } else {
            _ = try await downloader.download(variant: .nano8Bit) { p in progress(min(0.90, p * 0.90)) }
        }
        progress(0.90)
        if !speakerAssetsAvailable {
            do {
                let base = WhisperMeetingTranscriber.speakerDownloadBase(in: whisperDirectory)
                try MeetingSessionStore.privateDirectory(base)
                _ = try await SpeakerKit(PyannoteConfig(downloadBase: base.path, modelRepo: WhisperMeetingTranscriber.speakerRepository, download: true, load: false, verbose: false))
            } catch {
                if error is CancellationError { throw error }
                throw MeetingEngineError.modelDownload
            }
            guard speakerAssetsAvailable else { throw MeetingEngineError.modelDownload }
        }
        progress(0.97)
        try await load()
        progress(1)
    }

    func load() async throws {
        guard runtime.isSupportedHardware else { throw CohereRuntimeError.unsupportedArchitecture }
        let variant = effectivePostMeetingVariant
        guard let modelDir = cohereStore.readyModelURL(for: variant) else {
            throw MeetingEngineError.modelMissing
        }
        let speakerFolder = speakers == nil ? WhisperMeetingTranscriber.readySpeakerFolder(in: whisperDirectory) : nil
        let segmenterWorkers = min(6, max(4, ProcessInfo.processInfo.activeProcessorCount / 2))

        async let speechLoad: CohereRuntimeMemoryStats = runtime.load(variant: variant, modelDirectory: modelDir)
        async let speakerLoad: SpeakerKit? = {
            guard let speakerFolder else { return nil }
            let config = PyannoteConfig(
                modelFolder: speakerFolder.path,
                download: false,
                load: true,
                verbose: false,
                concurrentSegmenterWorkers: segmenterWorkers
            )
            return try? await SpeakerKit(config)
        }()

        _ = try await speechLoad
        lastLoadedVariant = variant
        if let loadedSpeakers = await speakerLoad { speakers = loadedSpeakers }
    }

    func unload() async {
        // After a 2B 8-bit post-meeting batch pass (~2.57 GB), terminate the helper process so macOS
        // reclaims 100% of Metal + RSS memory immediately instead of holding a large buffer pool.
        let terminate = (lastLoadedVariant == .full2B8Bit)
        await runtime.unload(terminateProcess: terminate)
        lastLoadedVariant = nil
        if let speakers { await speakers.unloadModels() }
        speakers = nil
    }

    /// Best-effort live preview for a single 20 s capture chunk using Nano 8-bit on the shared runtime.
    /// Never blocks capture or throws; returns nil when Nano 8-bit is unavailable.
    func transcribeLiveChunk(_ samples16k: [Float]) async -> String? {
        guard runtime.isSupportedHardware,
              samples16k.count >= 1_600,
              let modelDir = cohereStore.readyModelURL(for: .nano8Bit) else { return nil }
        do {
            let result = try await runtime.transcribe(
                samples16k: samples16k,
                variant: .nano8Bit,
                modelDirectory: modelDir,
                language: "auto",
                transcriptMode: "clean",
                maxTokens: 512
            )
            let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, SpeechLanguagePolicy.isAllowedTranscript(cleaned) else { return nil }
            return cleaned
        } catch {
            return nil
        }
    }

    func recognize(_ samples: [Float], progress: @escaping @Sendable (Double) -> Void) async throws -> MeetingRecognition {
        let total = Double(samples.count) / MeetingAudioAssembler.sampleRate
        let result = try await recognizeTracks([(.system, samples)], meetingAudioSeconds: total) { detail in
            progress(detail.fraction)
        }
        return result[.system] ?? MeetingRecognition(lines: [], turns: [], languages: [])
    }

    /// Diarizes each track with SpeakerKit, then decodes each speaker region with Cohere Transcribe 2
    /// (`language="auto"`, `transcript_mode="clean"`), preserving KO/EN code-switching across turn boundaries.
    func recognizeTracks(
        _ tracks: [(source: MeetingAudioSource, samples: [Float])],
        meetingAudioSeconds: Double,
        progress: @escaping @Sendable (MeetingTranscriptionProgress) -> Void
    ) async throws -> [MeetingAudioSource: MeetingRecognition] {
        guard runtime.isSupportedHardware else { throw CohereRuntimeError.unsupportedArchitecture }
        let variant = effectivePostMeetingVariant
        guard let modelDir = cohereStore.readyModelURL(for: variant) else {
            throw MeetingEngineError.modelMissing
        }
        guard !tracks.isEmpty else {
            progress(MeetingTranscriptionProgress(fraction: 1, processedAudioSeconds: meetingAudioSeconds, totalAudioSeconds: meetingAudioSeconds, estimatedRemainingSeconds: 0))
            return [:]
        }

        let began = Date()
        let rate = MeetingAudioAssembler.sampleRate
        let totalSamples = max(1.0, tracks.reduce(0.0) { $0 + Double($1.samples.count) })
        let diarizationShare = speakers == nil ? 0.02 : 0.12
        let decodeShare = 0.86

        progress(MeetingTranscriptionProgress(fraction: 0.02, processedAudioSeconds: 0, totalAudioSeconds: meetingAudioSeconds, estimatedRemainingSeconds: nil))

        // 1. SpeakerKit voice separation per track.
        var turnsByTrack = Array(repeating: [SpeakerTurn](), count: tracks.count)
        var diarizedSamples = 0.0
        for (trackIndex, track) in tracks.enumerated() {
            try Task.checkCancellation()
            let trackWeight = Double(track.samples.count) / totalSamples
            if let speakers {
                let baseFraction = 0.02 + (diarizationShare - 0.02) * (diarizedSamples / totalSamples)
                let spanFraction = (diarizationShare - 0.02) * trackWeight
                if let result = try? await speakers.diarize(audioArray: track.samples, options: PyannoteDiarizationOptions(), progressCallback: { p in
                    let f = baseFraction + spanFraction * min(1, max(0, p.fractionCompleted))
                    progress(MeetingTranscriptionProgress(fraction: f, processedAudioSeconds: 0, totalAudioSeconds: meetingAudioSeconds, estimatedRemainingSeconds: nil))
                }) {
                    turnsByTrack[trackIndex] = result.segments.compactMap { segment in
                        guard let speaker = segment.speaker.speakerId, segment.endTime > segment.startTime else { return nil }
                        return SpeakerTurn(speaker: speaker, startSeconds: Double(segment.startTime), endSeconds: Double(segment.endTime))
                    }
                }
            }
            diarizedSamples += Double(track.samples.count)
        }
        try Task.checkCancellation()
        let diarized = Date()
        progress(MeetingTranscriptionProgress(fraction: diarizationShare, processedAudioSeconds: 0, totalAudioSeconds: meetingAudioSeconds, estimatedRemainingSeconds: nil))

        // 2. Plan speech regions per track using existing MeetingSpeechRegions (single speaker per region).
        struct PlannedRegion {
            let trackIndex: Int
            let region: MeetingSpeechRegions.Region
            var duration: Double { max(0.1, region.endSeconds - region.startSeconds) }
        }
        var plannedRegions: [PlannedRegion] = []
        for (trackIndex, track) in tracks.enumerated() {
            let trackSeconds = Double(track.samples.count) / rate
            let rawPlanned = turnsByTrack[trackIndex].isEmpty
                ? [MeetingSpeechRegions.Region(startSeconds: 0, endSeconds: trackSeconds, speaker: nil)]
                : MeetingSpeechRegions.plan(turns: turnsByTrack[trackIndex], totalSeconds: trackSeconds)
            let planned = MeetingSpeechRegions.snapBoundariesToPauses(rawPlanned, samples: track.samples, sampleRate: rate)
            let windows = planned.flatMap { MeetingSpeechRegions.windows(for: $0, samples: track.samples, sampleRate: rate) }
            for region in windows {
                plannedRegions.append(PlannedRegion(trackIndex: trackIndex, region: region))
            }
        }
        let totalSpeechSeconds = max(0.1, plannedRegions.reduce(0.0) { $0 + $1.duration })

        // 3. Decode each region through the shared MLX runtime (`language="auto"`, `transcript_mode="clean"`).
        // Cohere Transcribe 2 natively switches between KO and EN within a window without Whisper's
        // per-window language-lock hallucinations at KO/EN speaker boundaries.
        var linesByTrack = Array(repeating: [TimedText](), count: tracks.count)
        var detectedLanguagesByTrack = Array(repeating: Set<String>(), count: tracks.count)
        var completedSpeech = 0.0
        var estimator = TranscriptionETAEstimator()
        estimator.start(at: ProcessInfo.processInfo.systemUptime)

        for item in plannedRegions {
            try Task.checkCancellation()
            let startIdx = max(0, min(tracks[item.trackIndex].samples.count, Int(item.region.startSeconds * rate)))
            let endIdx = max(startIdx, min(tracks[item.trackIndex].samples.count, Int(item.region.endSeconds * rate)))
            let slice = Array(tracks[item.trackIndex].samples[startIdx..<endIdx])
            if slice.count >= 1_600 {
                let res = try await runtime.transcribe(
                    samples16k: slice,
                    variant: variant,
                    modelDirectory: modelDir,
                    language: "auto",
                    transcriptMode: "clean",
                    maxTokens: 1024
                )
                let regionLength = item.region.endSeconds - item.region.startSeconds
                if !res.segments.isEmpty {
                    for seg in res.segments {
                        let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty, SpeechLanguagePolicy.isAllowedTranscript(text) else { continue }
                        let s = min(regionLength, max(0, seg.start))
                        let e = min(regionLength, max(s, seg.end))
                        linesByTrack[item.trackIndex].append(
                            TimedText(
                                startSeconds: item.region.startSeconds + s,
                                endSeconds: item.region.startSeconds + e,
                                text: text,
                                voice: item.region.speaker
                            )
                        )
                        Self.recordInferredLanguages(from: text, into: &detectedLanguagesByTrack[item.trackIndex])
                    }
                } else {
                    let text = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, SpeechLanguagePolicy.isAllowedTranscript(text) {
                        linesByTrack[item.trackIndex].append(
                            TimedText(
                                startSeconds: item.region.startSeconds,
                                endSeconds: item.region.endSeconds,
                                text: text,
                                voice: item.region.speaker
                            )
                        )
                        Self.recordInferredLanguages(from: text, into: &detectedLanguagesByTrack[item.trackIndex])
                    }
                }
            }

            completedSpeech += item.duration
            let decodeFraction = min(1, completedSpeech / totalSpeechSeconds)
            let overall = diarizationShare + decodeShare * decodeFraction
            let processedAudio = meetingAudioSeconds * decodeFraction
            let eta = estimator.update(completedWork: completedSpeech, totalWork: totalSpeechSeconds, now: ProcessInfo.processInfo.systemUptime)
            progress(MeetingTranscriptionProgress(
                fraction: overall,
                processedAudioSeconds: processedAudio,
                totalAudioSeconds: meetingAudioSeconds,
                estimatedRemainingSeconds: eta
            ))
        }

        progress(MeetingTranscriptionProgress(fraction: 1, processedAudioSeconds: meetingAudioSeconds, totalAudioSeconds: meetingAudioSeconds, estimatedRemainingSeconds: 0))

        if ProcessInfo.processInfo.environment["MEETING_ENGINE_TIMING"] != nil {
            FileHandle.standardError.write(Data(String(
                format: "TIMING engine=%@ tracks=%d audio=%.0fs voices=%.1fs regions=%d speech=%.0fs decode=%.1fs\n",
                variant.rawValue, tracks.count, meetingAudioSeconds, diarized.timeIntervalSince(began),
                plannedRegions.count, totalSpeechSeconds, Date().timeIntervalSince(diarized)
            ).utf8))
        }

        var output: [MeetingAudioSource: MeetingRecognition] = [:]
        for (trackIndex, track) in tracks.enumerated() {
            let lines = linesByTrack[trackIndex].sorted { $0.startSeconds < $1.startSeconds }
            let languages = SpeechLanguagePolicy.filterLanguages(Array(detectedLanguagesByTrack[trackIndex]))
            output[track.source] = MeetingRecognition(lines: lines, turns: turnsByTrack[trackIndex], languages: languages)
        }
        return output
    }

    /// Cohere Transcribe 2 does not emit language tags in `auto` mode; infer KO/EN metadata from script.
    private nonisolated static func recordInferredLanguages(from text: String, into set: inout Set<String>) {
        var hasHangul = false
        var hasLatin = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v) {
                hasHangul = true
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                hasLatin = true
            }
        }
        if hasHangul { set.insert("ko") }
        if hasLatin { set.insert("en") }
    }
}

/// Adaptive meeting transcriber that switches cleanly between WhisperKit (default, Intel Macs, fallback)
/// and Cohere Transcribe 2 (Apple Silicon opt-in: Nano 8-bit live + Nano/optional 2B 8-bit post-meeting pass).
actor AdaptiveMeetingTranscriber: MeetingTranscribing {
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ca.sundayable.sunday-voice", category: "meetings")

    private let whisper: any MeetingTranscribing
    private let cohere: CohereMeetingTranscriber
    private let cohereStore: CohereModelStore
    private let preferenceProvider: @Sendable () -> MeetingEnginePreference
    private let isAppleSilicon: Bool
    private var activeEngine: ResolvedMeetingEngine = .whisperKit

    init(
        whisperDirectory: URL,
        cohereStore: CohereModelStore = CohereModelStore(),
        runtime: any CohereInferenceClient = CohereMLXRuntime.shared,
        preferenceProvider: @escaping @Sendable () -> MeetingEnginePreference = { .whisperKit },
        isAppleSilicon: Bool = CohereMLXRuntime.isCurrentArchitectureSupported,
        whisperOverride: (any MeetingTranscribing)? = nil
    ) {
        self.whisper = whisperOverride ?? WhisperMeetingTranscriber(directory: whisperDirectory)
        self.cohereStore = cohereStore
        self.preferenceProvider = preferenceProvider
        self.isAppleSilicon = isAppleSilicon
        self.cohere = CohereMeetingTranscriber(
            whisperDirectory: whisperDirectory,
            cohereStore: cohereStore,
            runtime: runtime,
            variantProvider: {
                preferenceProvider().uses2BPostMeetingPass ? .full2B8Bit : .nano8Bit
            }
        )
    }

    /// Pure deterministic post-meeting engine resolution (unit-tested for Apple Silicon, Intel, opt-in, fallback).
    nonisolated static func resolveEngine(
        preference: MeetingEnginePreference,
        isAppleSilicon: Bool,
        nanoReady: Bool,
        full2BReady: Bool,
        whisperReady: Bool
    ) -> ResolvedMeetingEngine {
        guard isAppleSilicon, preference.usesCohere else {
            return .whisperKit
        }
        if preference == .cohereNanoAnd2B && full2BReady {
            return .cohere2B
        }
        if nanoReady {
            return .cohereNano
        }
        if full2BReady {
            return .cohere2B
        }
        return whisperReady ? .whisperKit : .cohereNano
    }

    nonisolated var resolvedEngine: ResolvedMeetingEngine {
        Self.resolveEngine(
            preference: preferenceProvider(),
            isAppleSilicon: isAppleSilicon,
            nanoReady: cohereStore.isAvailable(.nano8Bit),
            full2BReady: cohereStore.isAvailable(.full2B8Bit),
            whisperReady: whisper.assetsAvailable
        )
    }

    nonisolated var speechModelName: String {
        switch resolvedEngine {
        case .whisperKit: return whisper.speechModelName
        case .cohereNano: return CohereModelVariant.nano8Bit.rawValue
        case .cohere2B: return CohereModelVariant.full2B8Bit.rawValue
        }
    }

    nonisolated var speakerModelName: String { whisper.speakerModelName }

    nonisolated var assetsAvailable: Bool {
        let pref = preferenceProvider()
        if isAppleSilicon && pref.usesCohere {
            return cohere.assetsAvailable || whisper.assetsAvailable
        }
        return whisper.assetsAvailable
    }

    nonisolated var speakerAssetsAvailable: Bool { whisper.speakerAssetsAvailable }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let pref = preferenceProvider()
        if isAppleSilicon && pref.usesCohere {
            try await cohere.prepare(progress: progress)
        } else {
            try await whisper.prepare(progress: progress)
        }
    }

    func load() async throws {
        let chosen = resolvedEngine
        if chosen != .whisperKit {
            do {
                try await cohere.load()
                activeEngine = chosen
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard whisper.assetsAvailable else { throw error }
                Self.log.notice("meeting_cohere_load_fallback_whisper err=\(String(describing: type(of: error)), privacy: .public)")
            }
        }
        try await whisper.load()
        activeEngine = .whisperKit
    }

    func unload() async {
        await cohere.unload()
        await whisper.unload()
        activeEngine = .whisperKit
    }

    /// Live preview during an active meeting using Nano 8-bit when Cohere is opted in on Apple Silicon.
    func transcribeLiveChunk(_ samples16k: [Float]) async -> String? {
        guard isAppleSilicon, preferenceProvider().usesCohere else { return nil }
        return await cohere.transcribeLiveChunk(samples16k)
    }

    func recognize(_ samples: [Float], progress: @escaping @Sendable (Double) -> Void) async throws -> MeetingRecognition {
        let total = Double(samples.count) / MeetingAudioAssembler.sampleRate
        let res = try await recognizeTracks([(.system, samples)], meetingAudioSeconds: total) { detail in
            progress(detail.fraction)
        }
        return res[.system] ?? MeetingRecognition(lines: [], turns: [], languages: [])
    }

    func recognizeTracks(
        _ tracks: [(source: MeetingAudioSource, samples: [Float])],
        meetingAudioSeconds: Double,
        progress: @escaping @Sendable (MeetingTranscriptionProgress) -> Void
    ) async throws -> [MeetingAudioSource: MeetingRecognition] {
        if activeEngine != .whisperKit {
            do {
                return try await cohere.recognizeTracks(tracks, meetingAudioSeconds: meetingAudioSeconds, progress: progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard whisper.assetsAvailable else { throw error }
                Self.log.notice("meeting_cohere_decode_fallback_whisper err=\(String(describing: type(of: error)), privacy: .public)")
                try await whisper.load()
                activeEngine = .whisperKit
            }
        }
        return try await whisper.recognizeTracks(tracks, meetingAudioSeconds: meetingAudioSeconds, progress: progress)
    }
}
