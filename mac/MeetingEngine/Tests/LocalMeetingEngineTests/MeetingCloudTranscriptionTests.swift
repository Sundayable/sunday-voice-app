import AVFoundation
import Foundation
import XCTest
@testable import LocalMeetingEngine

final class MeetingCloudTranscriptionTests: XCTestCase {

    private final class StubLocalTranscriber: MeetingTranscribing, @unchecked Sendable {
        var assetsAvailable: Bool
        var speakerAssetsAvailable: Bool
        var speechModelName = "whisper-large-v3-turbo"
        var speakerModelName = "speakerkit"
        private let lock = NSLock()
        private var _recognizeCalls = 0
        var recognizeCalls: Int { lock.withLock { _recognizeCalls } }

        init(assetsAvailable: Bool = true, speakerAssetsAvailable: Bool = true) {
            self.assetsAvailable = assetsAvailable
            self.speakerAssetsAvailable = speakerAssetsAvailable
        }

        func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
            progress(1)
        }

        func load() async throws {
            guard assetsAvailable else { throw MeetingEngineError.modelMissing }
        }

        func unload() async {}

        func recognize(_ samples: [Float], progress: @escaping @Sendable (Double) -> Void) async throws -> MeetingRecognition {
            lock.withLock { _recognizeCalls += 1 }
            progress(1)
            return MeetingRecognition(
                lines: [TimedText(startSeconds: 0, endSeconds: 2, text: "Local fallback transcript")],
                turns: [SpeakerTurn(speaker: 0, startSeconds: 0, endSeconds: 2)],
                languages: ["en"]
            )
        }
    }

    private final class StubCloudTranscriber: MeetingCloudTranscribing, @unchecked Sendable {
        enum StubError: Error { case offline }
        private let lock = NSLock()
        private var _enabled: Bool
        var failTranscribe = false
        private(set) var createdSessions: [UUID] = []
        private(set) var uploadedChunks: [(sessionID: String, source: MeetingAudioSource, index: Int, bytes: Int, contentType: String)] = []
        private(set) var transcribedSources: [MeetingAudioSource] = []
        private(set) var deletedSessions: [String] = []

        init(enabled: Bool = true, failTranscribe: Bool = false) {
            self._enabled = enabled
            self.failTranscribe = failTranscribe
        }

        var isCloudEnabled: Bool {
            get { lock.withLock { _enabled } }
            set { lock.withLock { _enabled = newValue } }
        }

        func createSession(localSessionID: UUID) async throws -> String {
            lock.withLock {
                createdSessions.append(localSessionID)
            }
            return "srv-\(localSessionID.uuidString.prefix(8))"
        }

        func uploadChunk(serverSessionID: String, source: MeetingAudioSource, chunkIndex: Int, data: Data, contentType: String) async throws {
            lock.withLock {
                uploadedChunks.append((serverSessionID, source, chunkIndex, data.count, contentType))
            }
        }

        func transcribeTrack(serverSessionID: String, source: MeetingAudioSource, durationSeconds: Double) async throws -> MeetingCloudTrackResult {
            lock.withLock { transcribedSources.append(source) }
            if failTranscribe { throw StubError.offline }
            if source == .microphone {
                return MeetingCloudTrackResult(
                    lines: [MeetingCloudTimedText(startSeconds: 0.2, endSeconds: 1.8, text: "Hi everyone, let's get started.", speakerIndex: 0)],
                    languages: ["en"],
                    model: "scribe_v2",
                    audioDurationSeconds: durationSeconds
                )
            } else {
                return MeetingCloudTrackResult(
                    lines: [
                        MeetingCloudTimedText(startSeconds: 2.0, endSeconds: 7.0, text: "Sounds good, ready on our side.", speakerIndex: 0),
                        MeetingCloudTimedText(startSeconds: 7.5, endSeconds: 13.0, text: "I have the launch checklist open.", speakerIndex: 1),
                    ],
                    languages: ["en"],
                    model: "scribe_v2",
                    audioDurationSeconds: durationSeconds
                )
            }
        }

        func deleteSession(serverSessionID: String) async {
            lock.withLock { deletedSessions.append(serverSessionID) }
        }
    }

    private func makeToneSamples(seconds: Double, frequency: Double = 440) -> [Float] {
        let count = Int(MeetingAudioAssembler.sampleRate * seconds)
        return (0..<count).map { i in
            Float(sin(2.0 * Double.pi * frequency * Double(i) / MeetingAudioAssembler.sampleRate) * 0.25)
        }
    }

    private func seedPendingCapture(root: URL, workRoot: URL, sources: [MeetingAudioSource], seconds: Double = 3.0) throws -> (UUID, URL) {
        let store = try MeetingSessionStore(root: root, workRoot: workRoot)
        let dir = store.captureDirectory
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MeetingAudioAssembler.sampleRate, channels: 1, interleaved: false)!
        for source in sources {
            let samples = makeToneSamples(seconds: seconds, frequency: source == .microphone ? 440 : 660)
            let chunkID = UUID()
            let cafURL = dir.appendingPathComponent("\(chunkID.uuidString)-\(source.rawValue).caf")
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            var file: AVAudioFile? = try AVAudioFile(forWriting: cafURL, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file?.write(from: buffer)
            file = nil
            let chunk = MeetingChunk(
                id: chunkID,
                source: source,
                startSeconds: 0,
                durationSeconds: seconds,
                url: cafURL,
                rms: MeetingAudioAssembler.rms(samples)
            )
            try MeetingSessionStore.privateWrite(JSONEncoder().encode(chunk), to: cafURL.appendingPathExtension("json"))
        }
        return (store.sessionID, dir)
    }

    func testADTSEncodeSplitAndDecodeRoundTrip() throws {
        let samples = makeToneSamples(seconds: 12.0)
        let adts = try MeetingADTSAudioEncoder.encode(samples)
        XCTAssertGreaterThan(adts.count, 5_000, "12 seconds of 24 kbps ADTS AAC should be > 5 KB")
        XCTAssertEqual(adts[0], 0xFF)
        XCTAssertEqual(adts[1] & 0xF0, 0xF0)

        // Split into multiple frame-aligned chunks and concatenate back.
        let slices = MeetingADTSAudioEncoder.splitADTS(adts, maxBytes: 4096)
        XCTAssertGreaterThanOrEqual(slices.count, 2)
        for slice in slices {
            XCTAssertEqual(slice[0], 0xFF)
            XCTAssertEqual(slice[1] & 0xF0, 0xF0)
        }
        let rejoined = slices.reduce(Data(), +)
        XCTAssertEqual(rejoined, adts)

        // Verify AVAudioFile decodes the concatenated ADTS stream cleanly.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("adts-test-\(UUID().uuidString).aac")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try rejoined.write(to: tmp)
        let decoded = try MeetingAudioAssembler.read(tmp)
        XCTAssertGreaterThan(decoded.count, Int(MeetingAudioAssembler.sampleRate * 11.0))
    }

    func testProCloudTranscriptionSucceedsWithoutLocalModelsAndDiarizesSpeakers() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sv-cloud-ok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("Meetings", isDirectory: true)
        let work = tmp.appendingPathComponent("Capture", isDirectory: true)

        let local = StubLocalTranscriber(assetsAvailable: false, speakerAssetsAvailable: false)
        let cloud = StubCloudTranscriber(enabled: true, failTranscribe: false)
        let processor = MeetingPostProcessor(root: root, workRoot: work, engine: local, cloudProvider: cloud)

        let (sessionID, captureDir) = try seedPendingCapture(root: root, workRoot: work, sources: [.microphone, .system])
        let transcriptURL = try await processor.processDetailed(captureDir, keepAudio: false) { _ in }

        XCTAssertEqual(local.recognizeCalls, 0, "Local engine should not run when Pro Cloud succeeds")
        XCTAssertEqual(cloud.createdSessions, [sessionID])
        XCTAssertEqual(Set(cloud.transcribedSources), Set([.microphone, .system]))
        XCTAssertEqual(cloud.deletedSessions.count, 1, "Server session should be deleted right after transcription")
        XCTAssertTrue(cloud.uploadedChunks.allSatisfy { $0.contentType == "audio/aac" && $0.bytes > 0 })

        let text = try String(contentsOf: transcriptURL, encoding: .utf8)
        XCTAssertTrue(text.contains("Recorded on this Mac and transcribed with Sunday Voice Pro Cloud."))
        XCTAssertTrue(text.contains("You: Hi everyone, let's get started."))
        XCTAssertTrue(text.contains("Speaker 1: Sounds good, ready on our side."))
        XCTAssertTrue(text.contains("Speaker 2: I have the launch checklist open."))

        let doc = try XCTUnwrap(MeetingSessionStore.readDocument(in: transcriptURL.deletingLastPathComponent()))
        XCTAssertEqual(doc.transcription?.speechModel, "scribe_v2")
        XCTAssertEqual(doc.transcription?.mode, "cloud")
    }

    func testProCloudFailureFallsBackAutomaticallyToOnDeviceTranscriber() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sv-cloud-fb-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("Meetings", isDirectory: true)
        let work = tmp.appendingPathComponent("Capture", isDirectory: true)

        let local = StubLocalTranscriber(assetsAvailable: true, speakerAssetsAvailable: true)
        let cloud = StubCloudTranscriber(enabled: true, failTranscribe: true)
        let processor = MeetingPostProcessor(root: root, workRoot: work, engine: local, cloudProvider: cloud)

        let (_, captureDir) = try seedPendingCapture(root: root, workRoot: work, sources: [.microphone])
        let transcriptURL = try await processor.processDetailed(captureDir, keepAudio: false) { _ in }

        XCTAssertEqual(local.recognizeCalls, 1, "Should fall back to local transcriber when cloud fails")
        XCTAssertEqual(cloud.deletedSessions.count, 1, "Failed cloud session should still be cleaned up")

        let text = try String(contentsOf: transcriptURL, encoding: .utf8)
        XCTAssertTrue(text.contains("Recorded and transcribed on this Mac."))
        XCTAssertTrue(text.contains("Local fallback transcript"))

        let doc = try XCTUnwrap(MeetingSessionStore.readDocument(in: transcriptURL.deletingLastPathComponent()))
        XCTAssertEqual(doc.transcription?.mode, "local")
    }

    func testTranscribeOnMacOnlySkipsCloudCompletely() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sv-cloud-off-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("Meetings", isDirectory: true)
        let work = tmp.appendingPathComponent("Capture", isDirectory: true)

        let local = StubLocalTranscriber(assetsAvailable: true, speakerAssetsAvailable: true)
        let cloud = StubCloudTranscriber(enabled: false, failTranscribe: false)
        let processor = MeetingPostProcessor(root: root, workRoot: work, engine: local, cloudProvider: cloud)

        let (_, captureDir) = try seedPendingCapture(root: root, workRoot: work, sources: [.microphone])
        let transcriptURL = try await processor.processDetailed(captureDir, keepAudio: false) { _ in }

        XCTAssertEqual(local.recognizeCalls, 1)
        XCTAssertTrue(cloud.createdSessions.isEmpty, "Cloud API must never be called when local-only is enabled")
        XCTAssertTrue(cloud.uploadedChunks.isEmpty)
        XCTAssertTrue(cloud.transcribedSources.isEmpty)

        let text = try String(contentsOf: transcriptURL, encoding: .utf8)
        XCTAssertTrue(text.contains("Recorded and transcribed on this Mac."))
    }
}
