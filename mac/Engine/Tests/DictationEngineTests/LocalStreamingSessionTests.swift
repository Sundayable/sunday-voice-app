import XCTest
@testable import DictationEngine

final class LocalStreamingSessionTests: XCTestCase {
    private func makePCM(seconds: Double, amplitude: Int16) -> Data {
        let sampleCount = Int(seconds * 24_000)
        let samples = [Int16](repeating: amplitude, count: sampleCount)
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func testChunkerKeepsShortUtteranceIntact() {
        var chunker = LocalStreamingChunker(minChunkSeconds: 10, maxChunkSeconds: 22, pauseQuietSeconds: 0.22)
        let emitted1 = chunker.append(makePCM(seconds: 6.0, amplitude: 3000))
        let emitted2 = chunker.append(makePCM(seconds: 0.5, amplitude: 0))
        XCTAssertTrue(emitted1.isEmpty)
        XCTAssertTrue(emitted2.isEmpty)
        let tail = chunker.finish()
        XCTAssertEqual(tail?.count, Int(6.5 * 48_000))
    }

    func testChunkerSplitsAtNaturalPauseAfterMinChunk() {
        var chunker = LocalStreamingChunker(minChunkSeconds: 10, maxChunkSeconds: 22, pauseQuietSeconds: 0.22)
        XCTAssertTrue(chunker.append(makePCM(seconds: 10.0, amplitude: 3000)).isEmpty)
        let emitted = chunker.append(makePCM(seconds: 0.25, amplitude: 20))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertGreaterThanOrEqual(emitted[0].count, Int(10.2 * 48_000))

        XCTAssertTrue(chunker.append(makePCM(seconds: 3.0, amplitude: 3000)).isEmpty)
        let tail = chunker.finish()
        XCTAssertNotNil(tail)
        XCTAssertGreaterThanOrEqual(tail?.count ?? 0, Int(3.0 * 48_000))
    }

    func testChunkerSplitsAtEnergyValleyOnHardCap() {
        var chunker = LocalStreamingChunker(minChunkSeconds: 10, maxChunkSeconds: 22, pauseQuietSeconds: 0.22, valleySearchSeconds: 3.0)
        var pcm = Data()
        pcm.append(makePCM(seconds: 20.0, amplitude: 4000))
        pcm.append(makePCM(seconds: 0.1, amplitude: 300)) // energy valley above quiet threshold
        pcm.append(makePCM(seconds: 1.9, amplitude: 4000))

        let emitted = chunker.append(pcm)
        XCTAssertEqual(emitted.count, 1)
        // Should split inside the 20.0..20.1 s valley, leaving ~1.9 s in buffer.
        XCTAssertLessThan(emitted[0].count, Int(20.2 * 48_000))
        XCTAssertGreaterThan(emitted[0].count, Int(19.9 * 48_000))
        XCTAssertGreaterThan(chunker.bufferedBytes, Int(1.8 * 48_000))
    }

    func testChunkerDropsTinyTrailingSilenceAfterMidSpeechCommit() {
        var chunker = LocalStreamingChunker(minChunkSeconds: 10, maxChunkSeconds: 22, pauseQuietSeconds: 0.22)
        _ = chunker.append(makePCM(seconds: 10.0, amplitude: 3000))
        let emitted = chunker.append(makePCM(seconds: 0.25, amplitude: 0))
        XCTAssertEqual(emitted.count, 1)
        _ = chunker.append(makePCM(seconds: 0.05, amplitude: 0))
        XCTAssertNil(chunker.finish())
    }

    @MainActor
    func testStreamingSessionTranscribesMidSpeechAndReportsProgress() async throws {
        let spy = RecordingChunkTranscriber(outputs: ["첫 번째 문장.", "두 번째 문장."])
        let session = LocalStreamingSession(
            transcriber: spy,
            mode: .bilingual,
            chunker: LocalStreamingChunker(minChunkSeconds: 2.0, maxChunkSeconds: 5.0, pauseQuietSeconds: 0.2),
            promptTermsProvider: { ["Sunday Voice"] }
        )
        session.append(makePCM(seconds: 2.0, amplitude: 3000))
        session.append(makePCM(seconds: 0.25, amplitude: 0))
        XCTAssertTrue(session.hasCommittedMidSpeech)
        XCTAssertEqual(session.committedMidSpeechCount, 1)

        // Mid-speech chunk should already begin transcribing before seal/release.
        try await Task.sleep(nanoseconds: 30_000_000)
        let callsBeforeRelease = await spy.callCount
        XCTAssertEqual(callsBeforeRelease, 1)

        session.append(makePCM(seconds: 1.0, amplitude: 3000))
        session.seal()

        var progressUpdates: [Double] = []
        let text = try await session.finish { p in progressUpdates.append(p) }
        XCTAssertEqual(text, "첫 번째 문장. 두 번째 문장.")
        XCTAssertTrue(progressUpdates.contains(1.0))
        let totalCalls = await spy.callCount
        XCTAssertEqual(totalCalls, 2)
    }

    @MainActor
    func testCohereBackendPlugsIntoLocalStreamingChunkerAndPreservesOrder() async throws {
        let cohereSpy = RecordingChunkTranscriber(
            id: "cohere-transcribe-2.0-nano-8bit",
            outputs: ["첫 번째 청크입니다.", "Sounds good, let's ship it."]
        )
        XCTAssertEqual(cohereSpy.backendID, "cohere-transcribe-2.0-nano-8bit")
        let session = LocalStreamingSession(
            transcriber: cohereSpy,
            mode: .bilingual,
            chunker: LocalStreamingChunker(minChunkSeconds: 2.0, maxChunkSeconds: 5.0, pauseQuietSeconds: 0.2),
            promptTermsProvider: { [] }
        )
        session.append(makePCM(seconds: 2.0, amplitude: 3000))
        session.append(makePCM(seconds: 0.25, amplitude: 0))
        session.append(makePCM(seconds: 1.5, amplitude: 3000))
        session.seal()
        let text = try await session.finish()
        XCTAssertEqual(text, "첫 번째 청크입니다. Sounds good, let's ship it.")
    }
}

private actor RecordingChunkTranscriber: LocalDictationTranscriber {
    nonisolated let backendID: String
    nonisolated var isReady: Bool { true }
    private var outputs: [String]
    private(set) var callCount = 0

    init(id: String = "test-stream", outputs: [String]) {
        self.backendID = id
        self.outputs = outputs
    }

    func transcribe(pcm24kMono: Data, mode: DictationMode, promptTerms: [String]) async throws -> String {
        callCount += 1
        return outputs.isEmpty ? "" : outputs.removeFirst()
    }
}
