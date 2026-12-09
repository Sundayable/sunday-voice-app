import CryptoKit
import Foundation
import XCTest
@testable import LocalMeetingEngine

final class CohereEngineTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-engine-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    // MARK: - Helpers

    /// Creates a fake verified Cohere model folder using sparse/exact-size files for fast offline tests
    /// (writes real manifest + exact expected lengths without downloading 565 MB).
    private func seedReadyModel(_ variant: CohereModelVariant, in store: CohereModelStore) throws -> URL {
        let dir = store.modelDirectory(for: variant)
        try MeetingSessionStore.privateDirectory(store.rootDirectory)
        try MeetingSessionStore.privateDirectory(dir)
        for spec in variant.files {
            let url = dir.appendingPathComponent(spec.name)
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let fh = try FileHandle(forWritingTo: url)
            try fh.truncate(atOffset: UInt64(spec.expectedBytes))
            try fh.close()
        }
        try store.writeVerifiedManifest(for: variant)
        return dir
    }

    private func makeSyntheticPCM24k(seconds: Double) -> Data {
        let count = Int(seconds * 24_000)
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let v = sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0)
            samples[i] = Int16(v * 8_000.0)
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: - 1. Engine Selection Tests

    func testLocalDictationEngineSelectionAcrossHardwareAndPreferences() {
        // Apple Silicon + automatic: Cohere Nano when ready, else WhisperKit.
        XCTAssertEqual(
            HybridLocalDictation.selectEngine(preference: .automatic, isAppleSilicon: true, cohereReady: true, whisperReady: true),
            .cohereNano
        )
        XCTAssertEqual(
            HybridLocalDictation.selectEngine(preference: .automatic, isAppleSilicon: true, cohereReady: false, whisperReady: true),
            .whisperKit
        )
        // Explicit WhisperKit overrides Cohere even when Cohere is ready.
        XCTAssertEqual(
            HybridLocalDictation.selectEngine(preference: .whisperKit, isAppleSilicon: true, cohereReady: true, whisperReady: true),
            .whisperKit
        )
        // Intel Mac ALWAYS selects WhisperKit even when preference asks for Cohere.
        XCTAssertEqual(
            HybridLocalDictation.selectEngine(preference: .cohereNano, isAppleSilicon: false, cohereReady: true, whisperReady: true),
            .whisperKit
        )
        XCTAssertNil(
            HybridLocalDictation.selectEngine(preference: .automatic, isAppleSilicon: false, cohereReady: true, whisperReady: false)
        )
        XCTAssertNil(
            HybridLocalDictation.selectEngine(preference: .automatic, isAppleSilicon: true, cohereReady: false, whisperReady: false)
        )
    }

    func testMeetingEngineResolutionKeepsWhisperDefaultAndOptInOnAppleSilicon() {
        // WhisperKit stays default even when Cohere models are installed.
        XCTAssertEqual(
            AdaptiveMeetingTranscriber.resolveEngine(preference: .whisperKit, isAppleSilicon: true, nanoReady: true, full2BReady: true, whisperReady: true),
            .whisperKit
        )
        // Intel Mac always stays on WhisperKit.
        XCTAssertEqual(
            AdaptiveMeetingTranscriber.resolveEngine(preference: .cohereNanoAnd2B, isAppleSilicon: false, nanoReady: true, full2BReady: true, whisperReady: true),
            .whisperKit
        )
        // Apple Silicon opt-in Nano 8-bit.
        XCTAssertEqual(
            AdaptiveMeetingTranscriber.resolveEngine(preference: .cohereNano, isAppleSilicon: true, nanoReady: true, full2BReady: false, whisperReady: true),
            .cohereNano
        )
        // Apple Silicon opt-in 2B 8-bit post-meeting pass.
        XCTAssertEqual(
            AdaptiveMeetingTranscriber.resolveEngine(preference: .cohereNanoAnd2B, isAppleSilicon: true, nanoReady: true, full2BReady: true, whisperReady: true),
            .cohere2B
        )
        // 2B requested but not downloaded -> falls back cleanly to Nano 8-bit.
        XCTAssertEqual(
            AdaptiveMeetingTranscriber.resolveEngine(preference: .cohereNanoAnd2B, isAppleSilicon: true, nanoReady: true, full2BReady: false, whisperReady: true),
            .cohereNano
        )
        // Cohere requested but neither Cohere model downloaded -> falls back cleanly to WhisperKit.
        XCTAssertEqual(
            AdaptiveMeetingTranscriber.resolveEngine(preference: .cohereNano, isAppleSilicon: true, nanoReady: false, full2BReady: false, whisperReady: true),
            .whisperKit
        )
    }

    // MARK: - 2. Fallback Tests

    func testHybridLocalDictationFallsBackToWhisperOnCohereRuntimeError() async throws {
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("cohere"))
        _ = try seedReadyModel(.nano8Bit, in: store)
        let runtime = FakeCohereRuntime(shouldFailTranscribe: true)
        let cohere = CohereLocalDictation(store: store, runtime: runtime)
        let whisper = WhisperLocalDictation(directory: tempDir.appendingPathComponent("whisper"))
        let hybrid = HybridLocalDictation(
            cohere: cohere,
            whisper: whisper,
            preferenceProvider: { .automatic },
            isAppleSilicon: true,
            whisperReadyOverride: { true },
            whisperTranscribeOverride: { _, _, _, _ in "Whisper fallback succeeded." }
        )

        let outcome = try await hybrid.transcribe(
            pcm24kMono: makeSyntheticPCM24k(seconds: 1.5),
            languageHint: nil,
            promptTerms: ["Sunday Voice"],
            preferredLanguage: "ko"
        )
        XCTAssertEqual(outcome.engineUsed, .whisperKit)
        XCTAssertEqual(outcome.text, "Whisper fallback succeeded.")
        let calls = await runtime.transcribeCalls
        XCTAssertEqual(calls, 1)
    }

    func testHybridLocalDictationFallsBackToWhisperOnEmptySubstantialOutput() async throws {
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("cohere"))
        _ = try seedReadyModel(.nano8Bit, in: store)
        let runtime = FakeCohereRuntime(fixedOutput: "")
        let cohere = CohereLocalDictation(store: store, runtime: runtime)
        let whisper = WhisperLocalDictation(directory: tempDir.appendingPathComponent("whisper"))
        let hybrid = HybridLocalDictation(
            cohere: cohere,
            whisper: whisper,
            preferenceProvider: { .cohereNano },
            isAppleSilicon: true,
            whisperReadyOverride: { true },
            whisperTranscribeOverride: { _, _, _, _ in "Recovered by Whisper." }
        )

        let outcome = try await hybrid.transcribe(
            pcm24kMono: makeSyntheticPCM24k(seconds: 1.2),
            languageHint: nil,
            promptTerms: [],
            preferredLanguage: "ko"
        )
        XCTAssertEqual(outcome.engineUsed, .whisperKit)
        XCTAssertEqual(outcome.text, "Recovered by Whisper.")
    }

    func testAdaptiveMeetingTranscriberFallsBackToWhisperWhenCohereErrors() async throws {
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("cohere"))
        _ = try seedReadyModel(.nano8Bit, in: store)
        let runtime = FakeCohereRuntime(shouldFailLoad: true)
        let fakeWhisper = FakeWhisperMeetingEngine()
        let adaptive = AdaptiveMeetingTranscriber(
            whisperDirectory: tempDir.appendingPathComponent("whisper"),
            cohereStore: store,
            runtime: runtime,
            preferenceProvider: { .cohereNano },
            isAppleSilicon: true,
            whisperOverride: fakeWhisper
        )

        try await adaptive.load()
        let res = try await adaptive.recognizeTracks([(.system, [Float](repeating: 0.1, count: 16_000))], meetingAudioSeconds: 1.0) { _ in }
        XCTAssertEqual(res[.system]?.lines.first?.text, "Whisper meeting fallback line.")
    }

    // MARK: - 3. Consent, Disk Space & Checksum Verification Tests

    func testDownloaderRejectsIntelAndInsufficientDiskSpaceWithoutNetworkCall() async {
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("cohere"))
        let fetchCount = CounterBox()

        let intelDownloader = CohereModelDownloader(
            store: store,
            isAppleSilicon: false,
            diskSpaceProvider: { _ in 50_000_000_000 },
            fetcher: { _, _, _ in fetchCount.increment() }
        )
        do {
            _ = try await intelDownloader.download(variant: .nano8Bit) { _ in }
            XCTFail("Expected unsupportedArchitecture on Intel")
        } catch let err as CohereModelDownloadError {
            XCTAssertEqual(err, .unsupportedArchitecture)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(fetchCount.value, 0)

        let lowDiskDownloader = CohereModelDownloader(
            store: store,
            isAppleSilicon: true,
            diskSpaceProvider: { _ in 500_000_000 }, // 500 MB < 1.2 GB required for Nano
            fetcher: { _, _, _ in fetchCount.increment() }
        )
        do {
            _ = try await lowDiskDownloader.download(variant: .nano8Bit) { _ in }
            XCTFail("Expected insufficientDiskSpace")
        } catch let err as CohereModelDownloadError {
            XCTAssertEqual(err, .insufficientDiskSpace(availableBytes: 500_000_000, requiredBytes: CohereModelVariant.nano8Bit.minimumFreeDiskBytes))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(fetchCount.value, 0, "Disk space preflight must block before any network request")
    }

    func testDownloaderRejectsCorruptedChecksumAndLeavesModelNotReady() async {
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("cohere"))
        let downloader = CohereModelDownloader(
            store: store,
            isAppleSilicon: true,
            diskSpaceProvider: { _ in 10_000_000_000 },
            fetcher: { remote, dest, _ in
                // Match exact byte size of config.json (2422 bytes) but corrupt its content -> SHA-256 mismatch.
                let expected = CohereModelVariant.nano8Bit.files.first { $0.name == remote.lastPathComponent }?.expectedBytes ?? 16
                let bad = Data(repeating: 0x41, count: Int(expected))
                try bad.write(to: dest)
            }
        )
        do {
            _ = try await downloader.download(variant: .nano8Bit) { _ in }
            XCTFail("Expected checksumMismatch")
        } catch let err as CohereModelDownloadError {
            XCTAssertEqual(err, .checksumMismatch(file: "config.json"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertFalse(store.isAvailable(.nano8Bit))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.manifestURL(for: .nano8Bit).path))
    }

    func testModelStoreSha256HelperComputesExactDigest() throws {
        let file = tempDir.appendingPathComponent("sample.bin")
        let bytes = Data("sunday-voice-cohere-transcribe-2".utf8)
        try bytes.write(to: file)
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try CohereModelStore.sha256Hex(of: file), expected)
    }

    // MARK: - 4. Shared Runtime & Memory Lifecycle Tests

    func testSharedRuntimeReusesNanoAcrossDictationAndMeetingsAndTerminatesAfter2BPass() async throws {
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("cohere"))
        _ = try seedReadyModel(.nano8Bit, in: store)
        _ = try seedReadyModel(.full2B8Bit, in: store)

        let sharedRuntime = FakeCohereRuntime(
            fixedOutput: "안녕하세요. Sounds good. We merged the update."
        )
        let dictation = CohereLocalDictation(store: store, runtime: sharedRuntime)
        let meetingNano = CohereMeetingTranscriber(
            whisperDirectory: tempDir.appendingPathComponent("whisper"),
            cohereStore: store,
            runtime: sharedRuntime,
            variantProvider: { .nano8Bit }
        )
        let meeting2B = CohereMeetingTranscriber(
            whisperDirectory: tempDir.appendingPathComponent("whisper"),
            cohereStore: store,
            runtime: sharedRuntime,
            variantProvider: { .full2B8Bit }
        )

        // 1. Dictation warms Nano 8-bit on the shared runtime.
        await dictation.prewarm()
        let loadedAfterDictation = await sharedRuntime.loadedVariant
        XCTAssertEqual(loadedAfterDictation, .nano8Bit)

        // 2. Meeting (Nano) reuses the exact same shared runtime without terminating it.
        try await meetingNano.load()
        let loadCountNano = await sharedRuntime.loadCount
        XCTAssertEqual(loadCountNano, 1, "Meetings with Nano must reuse the already-loaded shared runtime")
        await meetingNano.unload()
        let terminatedAfterNano = await sharedRuntime.lastUnloadTerminatedProcess
        XCTAssertEqual(terminatedAfterNano, false)

        // 3. Post-meeting 2B batch pass switches shared runtime to 2B 8-bit, then terminates helper on unload to reclaim ~2.6 GB.
        try await meeting2B.load()
        let loaded2B = await sharedRuntime.loadedVariant
        XCTAssertEqual(loaded2B, .full2B8Bit)
        let recognized = try await meeting2B.recognizeTracks(
            [(.system, [Float](repeating: 0.05, count: 32_000))],
            meetingAudioSeconds: 2.0
        ) { _ in }
        XCTAssertEqual(recognized[.system]?.languages, ["en", "ko"])
        XCTAssertEqual(recognized[.system]?.lines.first?.text, "안녕하세요. Sounds good. We merged the update.")

        await meeting2B.unload()
        let terminatedAfter2B = await sharedRuntime.lastUnloadTerminatedProcess
        XCTAssertEqual(terminatedAfter2B, true, "Unloading 2B must terminate helper process to reclaim ~2.57 GB immediately")
        let loadedFinal = await sharedRuntime.loadedVariant
        XCTAssertNil(loadedFinal)
    }

    // MARK: - 5. Boundary Snapping Regression Test (KO/EN Speaker Switch)

    func testSnapBoundariesToPausesFixesLaggedDiarizerCutAtTurnBoundary() {
        // Synthetic 16 kHz track: speech 0..8.2s, clear 1.5s pause 8.2..9.7s, speech 9.7..15.5s.
        // Diarizer lags by ~1.5s and cuts at 10.5s (mid-sentence of Speaker 2).
        let sr = 16_000
        var samples = [Float](repeating: 0, count: 16 * sr)
        for i in 0..<Int(8.2 * Double(sr)) { samples[i] = 0.2 * sin(Float(i) * 0.1) }
        for i in Int(9.7 * Double(sr))..<Int(15.5 * Double(sr)) { samples[i] = 0.2 * sin(Float(i) * 0.1) }

        let lagged = [
            MeetingSpeechRegions.Region(startSeconds: 0.0, endSeconds: 10.5, speaker: 0),
            MeetingSpeechRegions.Region(startSeconds: 10.5, endSeconds: 15.5, speaker: 1),
        ]
        let snapped = MeetingSpeechRegions.snapBoundariesToPauses(lagged, samples: samples, sampleRate: Double(sr))
        XCTAssertEqual(snapped.count, 2)
        // Must snap cleanly into the 8.2..9.7s inter-turn silence (~8.95s) so Speaker 2 keeps opening words.
        XCTAssertEqual(snapped[0].endSeconds, 8.95, accuracy: 0.2)
        XCTAssertEqual(snapped[1].startSeconds, snapped[0].endSeconds, accuracy: 0.001)
    }

    // MARK: - 6. Live Native MLX Smoke Test (Apple Silicon + Cached Weights Only)

    func testRealNativeMLXHelperTranscribesKoreanAndEnglishFixturesAndReleasesMemory() async throws {
        guard CohereMLXRuntime.isCurrentArchitectureSupported else {
            throw XCTSkip("Apple Silicon required")
        }
        let fm = FileManager.default
        let helperCandidates = [
            ProcessInfo.processInfo.environment["SUNDAY_VOICE_COHERE_HELPER"],
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // LocalMeetingEngineTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // MeetingEngine
                .deletingLastPathComponent() // mac
                .deletingLastPathComponent() // repo root
                .appendingPathComponent("build/cohere-mlx-stage/SundayVoiceCohereMLX").path,
        ].compactMap { $0 }
        guard let helperPath = helperCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("SundayVoiceCohereMLX helper not staged on this host")
        }
        let cachedNano = URL(fileURLWithPath: "/Volumes/SundayableSSD/cache/hf_cohere_bench/hub/models--mlx-community--cohere-transcribe-2.0-nano-8bit/snapshots/a672c2ff33b580749bd81473b4526a1a0b021e9f")
        guard fm.fileExists(atPath: cachedNano.appendingPathComponent("model.safetensors").path) else {
            throw XCTSkip("Cached Cohere Nano 8-bit weights not mounted on this host")
        }

        // Link cached files into an isolated store with a verified manifest (zero copies, zero network).
        let store = CohereModelStore(rootDirectory: tempDir.appendingPathComponent("live-store"))
        let modelDir = store.modelDirectory(for: .nano8Bit)
        try MeetingSessionStore.privateDirectory(store.rootDirectory)
        try MeetingSessionStore.privateDirectory(modelDir)
        for spec in CohereModelVariant.nano8Bit.files {
            let src = cachedNano.appendingPathComponent(spec.name).resolvingSymlinksInPath()
            try fm.createSymbolicLink(at: modelDir.appendingPathComponent(spec.name), withDestinationURL: src)
        }
        try store.writeVerifiedManifest(for: .nano8Bit)

        let runtime = CohereMLXRuntime(supportedHardware: true, helperURLProvider: { URL(fileURLWithPath: helperPath) })
        let local = CohereLocalDictation(store: store, runtime: runtime)
        defer { Task { await runtime.unload(terminateProcess: true) } }

        func loadFixturePCM(_ name: String) throws -> Data {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "wav", subdirectory: "Fixtures"))
            let raw = try Data(contentsOf: url)
            let dataRange = try XCTUnwrap(raw.range(of: Data("data".utf8)))
            return raw.subdata(in: (dataRange.upperBound + 4)..<raw.count)
        }

        let koText = try await local.transcribe(pcm24kMono: try loadFixturePCM("ko_sentence_24k"), languageHint: nil, preferredLanguage: "en")
        XCTAssertTrue(koText.contains("발음") || koText.contains("버전"), "Unexpected KO output: \(koText)")

        let enText = try await local.transcribe(pcm24kMono: try loadFixturePCM("en_thanks_24k"), languageHint: nil, preferredLanguage: "ko")
        XCTAssertTrue(enText.lowercased().contains("thanks") || enText.lowercased().contains("good"), "Unexpected EN output: \(enText)")

        let statsLoaded = await runtime.memoryStats()
        XCTAssertGreaterThan(statsLoaded.activeMemoryBytes, 100_000_000)

        await runtime.unload(terminateProcess: true)
        let statsUnloaded = await runtime.memoryStats()
        XCTAssertEqual(statsUnloaded.activeMemoryBytes, 0)
        XCTAssertNil(statsUnloaded.loadedVariant)
    }
}

// MARK: - Test Doubles

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
}

private actor FakeCohereRuntime: CohereInferenceClient {
    nonisolated let isSupportedHardware: Bool
    private let shouldFailLoad: Bool
    private let shouldFailTranscribe: Bool
    private let fixedOutput: String

    private(set) var loadedVariant: CohereModelVariant?
    private(set) var loadCount = 0
    private(set) var transcribeCalls = 0
    private(set) var lastUnloadTerminatedProcess: Bool?

    init(
        isSupportedHardware: Bool = true,
        shouldFailLoad: Bool = false,
        shouldFailTranscribe: Bool = false,
        fixedOutput: String = "Synthetic Cohere output."
    ) {
        self.isSupportedHardware = isSupportedHardware
        self.shouldFailLoad = shouldFailLoad
        self.shouldFailTranscribe = shouldFailTranscribe
        self.fixedOutput = fixedOutput
    }

    func load(variant: CohereModelVariant, modelDirectory: URL) async throws -> CohereRuntimeMemoryStats {
        if shouldFailLoad { throw CohereRuntimeError.helperCrashed }
        if loadedVariant != variant {
            loadCount += 1
            loadedVariant = variant
        }
        return CohereRuntimeMemoryStats(activeMemoryBytes: 500_000_000, peakMemoryBytes: 600_000_000, rssBytes: 400_000_000, loadedVariant: variant)
    }

    func transcribe(
        samples16k: [Float],
        variant: CohereModelVariant,
        modelDirectory: URL,
        language: String,
        transcriptMode: String,
        maxTokens: Int
    ) async throws -> CohereRecognitionResult {
        transcribeCalls += 1
        if shouldFailTranscribe { throw CohereRuntimeError.helperCrashed }
        loadedVariant = variant
        let dur = Double(samples16k.count) / 16_000.0
        return CohereRecognitionResult(
            text: fixedOutput,
            segments: fixedOutput.isEmpty ? [] : [CohereRuntimeSegment(start: 0, end: dur, text: fixedOutput)],
            inferenceMs: 42.0
        )
    }

    func unload(terminateProcess: Bool) async {
        lastUnloadTerminatedProcess = terminateProcess
        loadedVariant = nil
    }

    func memoryStats() async -> CohereRuntimeMemoryStats {
        CohereRuntimeMemoryStats(loadedVariant: loadedVariant)
    }
}

private actor FakeWhisperMeetingEngine: MeetingTranscribing {
    nonisolated var assetsAvailable: Bool { true }
    nonisolated var speakerAssetsAvailable: Bool { true }
    nonisolated var speechModelName: String { WhisperMeetingTranscriber.modelName }
    nonisolated var speakerModelName: String { "fake-speaker" }
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws { progress(1) }
    func load() async throws {}
    func unload() async {}
    func recognize(_ samples: [Float], progress: @escaping @Sendable (Double) -> Void) async throws -> MeetingRecognition {
        progress(1)
        return MeetingRecognition(
            lines: [TimedText(startSeconds: 0, endSeconds: 1, text: "Whisper meeting fallback line.", voice: 0)],
            turns: [SpeakerTurn(speaker: 0, startSeconds: 0, endSeconds: 1)],
            languages: ["en"]
        )
    }
}
