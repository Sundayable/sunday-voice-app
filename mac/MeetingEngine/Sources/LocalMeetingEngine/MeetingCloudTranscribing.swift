import AVFoundation
import Foundation
import OSLog

/// One speaker-attributed utterance returned by the Pro cloud transcription API.
public struct MeetingCloudTimedText: Equatable, Sendable {
    public var startSeconds: TimeInterval
    public var endSeconds: TimeInterval
    public var text: String
    /// Zero-based speaker index within the source track (`speaker_0` -> 0), if diarized.
    public var speakerIndex: Int?

    public init(startSeconds: TimeInterval, endSeconds: TimeInterval, text: String, speakerIndex: Int? = nil) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
        self.speakerIndex = speakerIndex
    }
}

/// Diarized transcription output for one meeting audio source from Sunday Voice Pro Cloud.
public struct MeetingCloudTrackResult: Equatable, Sendable {
    public var lines: [MeetingCloudTimedText]
    public var languages: [String]
    public var model: String
    public var audioDurationSeconds: Double?

    public init(lines: [MeetingCloudTimedText], languages: [String], model: String = "scribe_v2", audioDurationSeconds: Double? = nil) {
        self.lines = lines
        self.languages = languages
        self.model = model
        self.audioDurationSeconds = audioDurationSeconds
    }
}

/// Bridge provided by the app shell so `LocalMeetingEngine` can upload encrypted meeting chunks
/// to Sunday Voice Pro Cloud without taking a dependency on auth/Keychain.
public protocol MeetingCloudTranscribing: Sendable {
    /// True only when the user is Pro-entitled AND has not enabled "Transcribe on this Mac only".
    var isCloudEnabled: Bool { get }
    /// Create or look up a server transcription session for this local recording UUID.
    func createSession(localSessionID: UUID) async throws -> String
    /// Upload one encoded audio chunk (`audio/aac` ADTS) for a source at a 0-based sequential index.
    func uploadChunk(serverSessionID: String, source: MeetingAudioSource, chunkIndex: Int, data: Data, contentType: String) async throws
    /// Run diarized cloud transcription on all uploaded chunks for a single source.
    func transcribeTrack(serverSessionID: String, source: MeetingAudioSource, durationSeconds: Double) async throws -> MeetingCloudTrackResult
    /// Best-effort cleanup of the server session after transcription finishes or cancels.
    func deleteSession(serverSessionID: String) async
}

/// Encodes 16 kHz mono Float32 samples into self-framing MPEG-4 ADTS AAC (`audio/aac`).
/// Because every ADTS frame carries its own sync header, sequential chunks concatenate cleanly
/// byte-for-byte on the server into one continuous stream for cross-meeting diarization.
public enum MeetingADTSAudioEncoder {
    public static let sampleRate: Double = 16_000
    public static let bitRate: Int = 24_000
    /// Target byte budget per uploaded chunk (comfortably under the 3.5 MB server chunk ceiling).
    public static let maxChunkBytes: Int = 2_500_000

    public static func encode(_ samples: [Float]) throws -> Data {
        guard !samples.isEmpty else { return Data() }
        guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw MeetingEngineError.audioFormat
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        guard let outputFormat = AVAudioFormat(settings: settings),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw MeetingEngineError.audioFormat
        }

        let maxPacketSize = max(converter.maximumOutputPacketSize, 1024)
        let packetCapacity: AVAudioPacketCount = 64
        let outputBuffer = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: packetCapacity, maximumPacketSize: maxPacketSize)

        let blockSize = Int(sampleRate) * 10
        var offset = 0
        var result = Data()
        // 24 kbps = 3000 bytes/sec + ~8% ADTS header overhead
        result.reserveCapacity(Int(Double(samples.count) / sampleRate * 3_400) + 1024)

        var done = false
        while !done {
            outputBuffer.packetCount = 0
            outputBuffer.byteLength = 0
            var convertError: NSError?
            let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
                guard offset < samples.count else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let count = min(blockSize, samples.count - offset)
                guard let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count)),
                      let channel = pcm.floatChannelData else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                samples.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        channel[0].update(from: base + offset, count: count)
                    }
                }
                pcm.frameLength = AVAudioFrameCount(count)
                offset += count
                outStatus.pointee = .haveData
                return pcm
            }

            if status == .error || convertError != nil {
                throw MeetingEngineError.audioFormat
            }

            let count = Int(outputBuffer.packetCount)
            if count > 0, let descs = outputBuffer.packetDescriptions {
                let rawBase = outputBuffer.data.assumingMemoryBound(to: UInt8.self)
                for i in 0..<count {
                    let desc = descs[i]
                    let packetBytes = Int(desc.mDataByteSize)
                    guard packetBytes > 0 else { continue }
                    let packetStart = Int(desc.mStartOffset)
                    result.append(contentsOf: adtsHeader(packetByteCount: packetBytes))
                    result.append(rawBase.advanced(by: packetStart), count: packetBytes)
                }
            }

            if status == .endOfStream || (status == .inputRanDry && offset >= samples.count && count == 0) {
                done = true
            }
        }
        return result
    }

    /// Splits a contiguous ADTS byte stream into chunks of at most `maxBytes` each,
    /// aligned cleanly on ADTS frame boundaries so every chunk is independently valid ADTS.
    public static func splitADTS(_ data: Data, maxBytes: Int = maxChunkBytes) -> [Data] {
        guard !data.isEmpty else { return [] }
        let limit = max(4096, maxBytes)
        if data.count <= limit { return [data] }

        var slices: [Data] = []
        var chunkStart = 0
        var cursor = 0
        let total = data.count

        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            while cursor < total {
                var frameLen = 0
                if cursor + 7 <= total, bytes[cursor] == 0xFF, (bytes[cursor + 1] & 0xF0) == 0xF0 {
                    frameLen = (Int(bytes[cursor + 3] & 0x03) << 11)
                        | (Int(bytes[cursor + 4]) << 3)
                        | (Int(bytes[cursor + 5] & 0xE0) >> 5)
                }
                if frameLen < 7 || cursor + frameLen > total {
                    // Fallback: split remaining bytes directly if stream isn't ADTS-framed.
                    let end = min(total, chunkStart + limit)
                    slices.append(data.subdata(in: chunkStart..<end))
                    chunkStart = end
                    cursor = end
                    continue
                }
                if cursor > chunkStart, (cursor - chunkStart) + frameLen > limit {
                    slices.append(data.subdata(in: chunkStart..<cursor))
                    chunkStart = cursor
                }
                cursor += frameLen
            }
        }

        if chunkStart < total {
            slices.append(data.subdata(in: chunkStart..<total))
        }
        return slices
    }

    /// 7-byte MPEG-4 ADTS header for AAC-LC (profile=1), 16 kHz (freqIdx=8), mono (chanCfg=1).
    private static func adtsHeader(packetByteCount: Int) -> [UInt8] {
        let frameLength: Int = 7 + packetByteCount
        // profile=1 (AAC-LC) << 6 = 0x40, freqIdx=8 (16 kHz) << 2 = 0x20, chanCfg=1 >> 2 = 0 -> 0x60
        let b2: UInt8 = 0x60
        // (chanCfg=1 & 0x03) << 6 = 0x40
        let lenHigh: Int = (frameLength >> 11) & 0x03
        let b3: UInt8 = 0x40 | UInt8(lenHigh)
        let lenMid: Int = (frameLength >> 3) & 0xFF
        let b4: UInt8 = UInt8(lenMid)
        let lenLow: Int = (frameLength & 0x07) << 5
        let b5: UInt8 = UInt8(lenLow) | 0x1F
        return [0xFF, 0xF1, b2, b3, b4, b5, 0xFC]
    }
}

/// Snapshot of live-uploaded state handed off from capture to `MeetingPostProcessor`.
struct MeetingLiveUploadHandoff: Sendable {
    struct TrackState: Sendable {
        var uploadedChunks: Int
        var uploadedSampleCount: Int
        var isClean: Bool
    }
    var serverSessionID: String?
    var tracks: [MeetingAudioSource: TrackState]
}

/// Background uploader that streams ~2-minute ADTS AAC batches during live meeting recording
/// so post-stop transcription starts almost immediately after the call ends.
/// Any error is non-fatal and silently marks the affected track for full post-stop upload.
actor MeetingLiveCloudUploader {
    private static let log = Logger(subsystem: "ca.sundayable.sunday-voice", category: "meetings")
    /// Flush every ~120 seconds of captured audio per track (~360 KB ADTS per chunk).
    private let batchDurationSeconds: TimeInterval
    private var provider: (any MeetingCloudTranscribing)?

    private struct SessionUploadState {
        var serverSessionID: String?
        var pendingChunks: [MeetingAudioSource: [MeetingChunk]] = [:]
        var uploadedChunks: [MeetingAudioSource: Int] = [:]
        var uploadedSampleCount: [MeetingAudioSource: Int] = [:]
        var dirtySources: Set<MeetingAudioSource> = []
        var activeFlush: Task<Void, Never>?
    }

    private var sessions: [UUID: SessionUploadState] = [:]

    init(provider: (any MeetingCloudTranscribing)? = nil, batchDurationSeconds: TimeInterval = 120) {
        self.provider = provider
        self.batchDurationSeconds = batchDurationSeconds
    }

    func setProvider(_ provider: (any MeetingCloudTranscribing)?) {
        self.provider = provider
    }

    func observe(_ chunk: MeetingChunk, sessionID: UUID) {
        guard let provider, provider.isCloudEnabled else { return }
        var state = sessions[sessionID] ?? SessionUploadState()
        guard !state.dirtySources.contains(chunk.source) else { return }
        state.pendingChunks[chunk.source, default: []].append(chunk)
        let bufferedSeconds = state.pendingChunks[chunk.source, default: []].reduce(0.0) { $0 + $1.durationSeconds }
        sessions[sessionID] = state
        if bufferedSeconds >= batchDurationSeconds {
            scheduleFlush(sessionID: sessionID, source: chunk.source, provider: provider)
        }
    }

    private func scheduleFlush(sessionID: UUID, source: MeetingAudioSource, provider: any MeetingCloudTranscribing) {
        guard var state = sessions[sessionID],
              !state.dirtySources.contains(source),
              let batch = state.pendingChunks[source], !batch.isEmpty else { return }
        state.pendingChunks[source] = []
        let previous = state.activeFlush
        let task = Task {
            await previous?.value
            await self.flushBatch(sessionID: sessionID, source: source, chunks: batch, provider: provider)
        }
        state.activeFlush = task
        sessions[sessionID] = state
    }

    private func flushBatch(sessionID: UUID, source: MeetingAudioSource, chunks: [MeetingChunk], provider: any MeetingCloudTranscribing) async {
        guard let state = sessions[sessionID], !state.dirtySources.contains(source), provider.isCloudEnabled else { return }
        let startSampleCount = state.uploadedSampleCount[source] ?? 0
        let sampleRate = MeetingAudioAssembler.sampleRate
        let assembled: (samples: [Float], unreadable: Int) = await Task.detached {
            var out: [Float] = []
            var unreadable = 0
            var currentSamples = startSampleCount
            let ordered = chunks.sorted { $0.startSeconds < $1.startSeconds }
            for chunk in ordered {
                guard let audio = try? MeetingAudioAssembler.read(chunk.url), !audio.isEmpty else {
                    unreadable += 1
                    continue
                }
                let position = Int((chunk.startSeconds * sampleRate).rounded())
                if position > currentSamples + Int(sampleRate / 4) {
                    let pad = position - currentSamples
                    out.append(contentsOf: repeatElement(0, count: pad))
                    currentSamples += pad
                }
                out.append(contentsOf: audio)
                currentSamples += audio.count
            }
            return (out, unreadable)
        }.value

        guard assembled.unreadable == 0, !assembled.samples.isEmpty else {
            markDirty(sessionID: sessionID, source: source)
            return
        }

        do {
            let adts = try await Task.detached { try MeetingADTSAudioEncoder.encode(assembled.samples) }.value
            guard !adts.isEmpty else { return }
            let serverID: String
            if let existing = sessions[sessionID]?.serverSessionID {
                serverID = existing
            } else {
                serverID = try await provider.createSession(localSessionID: sessionID)
                sessions[sessionID]?.serverSessionID = serverID
            }
            let slices = MeetingADTSAudioEncoder.splitADTS(adts)
            var nextIndex = sessions[sessionID]?.uploadedChunks[source] ?? 0
            for slice in slices {
                try await provider.uploadChunk(
                    serverSessionID: serverID,
                    source: source,
                    chunkIndex: nextIndex,
                    data: slice,
                    contentType: "audio/aac"
                )
                nextIndex += 1
            }
            if var updated = sessions[sessionID] {
                updated.uploadedChunks[source] = nextIndex
                updated.uploadedSampleCount[source] = startSampleCount + assembled.samples.count
                sessions[sessionID] = updated
            }
        } catch {
            Self.log.notice("meeting_live_upload_deferred session=\(sessionID.uuidString, privacy: .public) source=\(source.rawValue, privacy: .public)")
            markDirty(sessionID: sessionID, source: source)
        }
    }

    private func markDirty(sessionID: UUID, source: MeetingAudioSource) {
        sessions[sessionID]?.dirtySources.insert(source)
        sessions[sessionID]?.pendingChunks[source] = []
    }

    /// Waits for any in-flight live upload and transfers ownership to `MeetingPostProcessor`.
    func takeHandoff(sessionID: UUID) async -> MeetingLiveUploadHandoff? {
        guard let state = sessions[sessionID] else { return nil }
        await state.activeFlush?.value
        guard let finalState = sessions.removeValue(forKey: sessionID) else { return nil }
        var tracks: [MeetingAudioSource: MeetingLiveUploadHandoff.TrackState] = [:]
        for source in MeetingAudioSource.allCases {
            let count = finalState.uploadedChunks[source] ?? 0
            let sampleCount = finalState.uploadedSampleCount[source] ?? 0
            let clean = !finalState.dirtySources.contains(source) && count > 0
            tracks[source] = .init(uploadedChunks: count, uploadedSampleCount: sampleCount, isClean: clean)
        }
        return MeetingLiveUploadHandoff(serverSessionID: finalState.serverSessionID, tracks: tracks)
    }
}
