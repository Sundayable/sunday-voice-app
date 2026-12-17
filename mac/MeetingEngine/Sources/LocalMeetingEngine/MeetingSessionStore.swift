import Darwin
import Foundation
import OSLog

/// Kept inside a recording's capture folder from the first second until its transcript is final.
/// It is how an interrupted or not-yet-transcribed recording is found again after a restart.
struct PendingRecording: Codable, Equatable, Sendable {
    var sessionID: UUID
    var sessionFolder: String
    var startedAt: Date
    var attempts: Int = 0
    static let fileName = "Session.json"
}

/// The recording stage: audio files and timing metadata only. No speech model is involved.
actor MeetingSessionStore {
    nonisolated let sessionID: UUID
    nonisolated let sessionDirectory: URL
    nonisolated let captureDirectory: URL
    nonisolated let transcriptURL: URL
    private var document: MeetingDocument
    private var timeline = RecordingAudioTimeline()

    init(root: URL, workRoot: URL, startedAt: Date = Date(), sessionID: UUID = UUID(), context: RecordingMeetingContext? = nil, sourceDevice: String = "mac") throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let folder = "\(formatter.string(from: startedAt))_\(sessionID.uuidString.prefix(8))"
        self.sessionID = sessionID
        sessionDirectory = root.appendingPathComponent(folder, isDirectory: true)
        captureDirectory = workRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        transcriptURL = sessionDirectory.appendingPathComponent("Transcript.txt")
        document = MeetingDocument(version: 3, sessionID: sessionID, startedAt: startedAt, finishedAt: nil,
                                   model: "", segments: [], recoveredChunkCount: 0,
                                   incomplete: true, notes: [], recording: RecordingMetadata(recordingID: sessionID.uuidString, sourceDevice: sourceDevice, meeting: context))
        for folder in [root, workRoot, sessionDirectory, captureDirectory] { try Self.privateDirectory(folder) }
        let marker = PendingRecording(sessionID: sessionID, sessionFolder: folder, startedAt: startedAt)
        try Self.writeMarker(marker, in: captureDirectory)
        try Self.writeDocument(document, directory: sessionDirectory)
    }

    /// Timing only. The audio file stays where capture wrote it.
    func observe(_ chunk: MeetingChunk) throws {
        if var recording = document.recording {
            timeline.observe(chunk, metadata: &recording)
            document.recording = recording
            try Self.writeDocument(document, directory: sessionDirectory)
        }
    }

    func recordGap(from start: TimeInterval, to end: TimeInterval) throws {
        document.notes.append(String(format: "Audio capture gap: %.1f–%.1f seconds. Capture resumed automatically.", start, end))
        try Self.writeDocument(document, directory: sessionDirectory)
    }

    /// Capture has ended and every audio file is closed. The transcript is written later, offline.
    func finishRecording(incomplete: Bool, note: String? = nil) throws -> URL {
        // A final buffer may have been closed after the last stream element was delivered.
        for chunk in MeetingAudioAssembler.chunks(in: captureDirectory) { try observe(chunk) }
        document.incomplete = incomplete
        document.recordingEndedAt = Date()
        if let note, !note.isEmpty { document.notes.append(note) }
        try Self.writeDocument(document, directory: sessionDirectory)
        return transcriptURL
    }

    static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func privateWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func writeMarker(_ marker: PendingRecording, in captureDirectory: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try privateWrite(encoder.encode(marker), to: captureDirectory.appendingPathComponent(PendingRecording.fileName))
    }

    static func readMarker(in captureDirectory: URL) -> PendingRecording? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: captureDirectory.appendingPathComponent(PendingRecording.fileName)) else { return nil }
        return try? decoder.decode(PendingRecording.self, from: data)
    }

    static func readDocument(in directory: URL) -> MeetingDocument? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("Transcript.json")) else { return nil }
        return try? decoder.decode(MeetingDocument.self, from: data)
    }

    private static let stagedTextName = ".Transcript-final.txt"

    static func isComplete(_ document: MeetingDocument) -> Bool {
        document.finishedAt != nil && document.recoveredChunkCount == 0 &&
            (document.transcription != nil || !document.model.isEmpty || !document.segments.isEmpty)
    }

    static func writeDocument(_ document: MeetingDocument, directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(document)
        let text = Data(MeetingTranscriptBuilder.text(for: document).utf8)
        let jsonURL = directory.appendingPathComponent("Transcript.json")
        let textURL = directory.appendingPathComponent("Transcript.txt")
        if isComplete(document) {
            // The atomic JSON replacement commits the result. After that, recovery can publish
            // the staged text without decoding audio, even if we die before the rename or cleanup.
            try privateWrite(text, to: directory.appendingPathComponent(stagedTextName))
        } else {
            try privateWrite(text, to: textURL)
        }
        if let recording = document.recording {
            try privateWrite(encoder.encode(recording), to: directory.appendingPathComponent("RecordingMetadata.json"))
        }
        try privateWrite(json, to: jsonURL)
        if isComplete(document) { try publishCommittedText(document, in: directory) }
    }

    static func publishCommittedText(_ document: MeetingDocument, in directory: URL) throws {
        let staged = directory.appendingPathComponent(stagedTextName)
        let text = directory.appendingPathComponent("Transcript.txt")
        if FileManager.default.fileExists(atPath: staged.path) {
            // The staging file disappears in the same operation that publishes the text.
            guard rename(staged.path, text.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else if !FileManager.default.fileExists(atPath: text.path) {
            try privateWrite(Data(MeetingTranscriptBuilder.text(for: document).utf8), to: text)
        } else if let existing = try? String(contentsOf: text, encoding: .utf8),
                  existing.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(4).first == "Transcript pending." {
            // Older builds committed JSON first and could leave the original pending text.
            try privateWrite(Data(MeetingTranscriptBuilder.text(for: document).utf8), to: text)
        }
    }

}

/// Turns saved recordings into speaker-labelled transcripts, one at a time, after capture.
/// A recording is removed from the capture folder only once its transcript is safely written.
actor MeetingPostProcessor {
    static let maxAttempts = 3
    private static let log = Logger(subsystem: "ca.sundayable.sunday-voice", category: "meetings")
    private let root: URL
    private let workRoot: URL
    private let engine: any MeetingTranscribing
    private var cloudProvider: (any MeetingCloudTranscribing)?
    private let liveUploader: MeetingLiveCloudUploader?
    /// Recordings being processed right now. An actor still interleaves at every `await`,
    /// so a second request for the same recording must be refused, not run alongside the first.
    private var inFlight: Set<String> = []
    private static let cleanupSuffix = ".transcript-committed"

    init(root: URL, workRoot: URL, engine: any MeetingTranscribing,
         cloudProvider: (any MeetingCloudTranscribing)? = nil,
         liveUploader: MeetingLiveCloudUploader? = nil) {
        self.root = root
        self.workRoot = workRoot
        self.engine = engine
        self.cloudProvider = cloudProvider
        self.liveUploader = liveUploader
    }

    func setCloudProvider(_ provider: (any MeetingCloudTranscribing)?) {
        self.cloudProvider = provider
    }

    /// Recordings waiting for a transcript, oldest first. The one still being captured is excluded.
    nonisolated func pending(excluding active: UUID? = nil) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: workRoot, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> (URL, Date)? in
            guard let marker = MeetingSessionStore.readMarker(in: folder), marker.sessionID != active,
                  marker.attempts < Self.maxAttempts, completedDocument(for: marker) == nil else { return nil }
            return (folder, marker.startedAt)
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Recovery runs even on a Mac where the speech model is unavailable.
    func reconcileCompletedTranscripts() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: workRoot, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let name = folder.lastPathComponent
            if name.hasSuffix(Self.cleanupSuffix), UUID(uuidString: String(name.dropLast(Self.cleanupSuffix.count))) != nil {
                try? FileManager.default.removeItem(at: folder)
            } else if !inFlight.contains(name), let marker = MeetingSessionStore.readMarker(in: folder),
                      let document = completedDocument(for: marker) {
                do {
                    try MeetingSessionStore.publishCommittedText(document, in: sessionDirectory(for: marker))
                    cleanCapture(folder)
                } catch {
                    Self.log.error("meeting_committed_text_recovery_failed")
                }
            }
        }
    }

    private nonisolated func sessionDirectory(for marker: PendingRecording) -> URL {
        root.appendingPathComponent(marker.sessionFolder, isDirectory: true)
    }

    private nonisolated func completedDocument(for marker: PendingRecording) -> MeetingDocument? {
        guard let document = MeetingSessionStore.readDocument(in: sessionDirectory(for: marker)),
              document.sessionID == marker.sessionID, MeetingSessionStore.isComplete(document) else { return nil }
        return document
    }

    private func cleanCapture(_ directory: URL) {
        // A crash during recursive removal may delete Session.json before the audio. Rename first
        // so the next launch can finish the cleanup without depending on the marker.
        let tombstone = directory.appendingPathExtension(String(Self.cleanupSuffix.dropFirst()))
        do {
            try FileManager.default.moveItem(at: directory, to: tombstone)
            try FileManager.default.removeItem(at: tombstone)
        } catch {
            Self.log.error("meeting_committed_capture_cleanup_deferred")
        }
    }

    /// Re-queues a recording whose audio was parked in `Recovery Audio` after repeated transient failures
    /// (for example low disk space) so offline transcription can run again locally without losing audio.
    @discardableResult
    func requeueParkedRecovery(in sessionDirectory: URL) throws -> URL? {
        let recovery = sessionDirectory.appendingPathComponent("Recovery Audio", isDirectory: true)
        guard FileManager.default.fileExists(atPath: recovery.path),
              var document = MeetingSessionStore.readDocument(in: sessionDirectory),
              !MeetingSessionStore.isComplete(document) else { return nil }
        let files = ((try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "caf" || $0.pathExtension == "json" }
        guard !files.isEmpty else { return nil }
        let captureDirectory = workRoot.appendingPathComponent(document.sessionID.uuidString, isDirectory: true)
        try MeetingSessionStore.privateDirectory(captureDirectory)
        for file in files {
            let dest = captureDirectory.appendingPathComponent(file.lastPathComponent)
            if !FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.moveItem(at: file, to: dest)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        }
        let marker = PendingRecording(sessionID: document.sessionID, sessionFolder: sessionDirectory.lastPathComponent,
                                      startedAt: document.startedAt, attempts: 0)
        try MeetingSessionStore.writeMarker(marker, in: captureDirectory)
        document.finishedAt = nil
        document.recoveredChunkCount = 0
        try MeetingSessionStore.writeDocument(document, directory: sessionDirectory)
        try? FileManager.default.removeItem(at: recovery)
        Self.log.notice("meeting_recovery_requeued session=\(document.sessionID.uuidString, privacy: .public)")
        return captureDirectory
    }

    /// Writes the final transcript for one recording and returns its location.
    func process(_ captureDirectory: URL, keepAudio: Bool, allowCloud: Bool = true, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await processDetailed(captureDirectory, keepAudio: keepAudio, allowCloud: allowCloud) { detail in progress(detail.fraction) }
    }

    /// Writes the final transcript for one recording, reporting structured audio progress and live ETA.
    func processDetailed(_ captureDirectory: URL, keepAudio: Bool, allowCloud: Bool = true, progress: @escaping @Sendable (MeetingTranscriptionProgress) -> Void) async throws -> URL {
        guard var marker = MeetingSessionStore.readMarker(in: captureDirectory) else { throw MeetingEngineError.invalidFile }
        guard inFlight.insert(captureDirectory.lastPathComponent).inserted else { throw MeetingEngineError.busy }
        defer { inFlight.remove(captureDirectory.lastPathComponent) }
        let sessionDirectory = sessionDirectory(for: marker)
        try MeetingSessionStore.privateDirectory(sessionDirectory)
        var document = MeetingSessionStore.readDocument(in: sessionDirectory)
            ?? MeetingDocument(version: 3, sessionID: marker.sessionID, startedAt: marker.startedAt, finishedAt: nil, model: "",
                               segments: [], recoveredChunkCount: 0, incomplete: true, notes: [],
                               recording: RecordingMetadata(recordingID: marker.sessionID.uuidString))
        guard document.sessionID == marker.sessionID else { throw MeetingEngineError.invalidFile }
        if MeetingSessionStore.isComplete(document) {
            try MeetingSessionStore.publishCommittedText(document, in: sessionDirectory)
            cleanCapture(captureDirectory)
            return sessionDirectory.appendingPathComponent("Transcript.txt")
        }
        let chunks = MeetingAudioAssembler.chunks(in: captureDirectory)
        // A prior build may have parked audio, then exited before removing an empty capture folder.
        if document.finishedAt != nil, chunks.isEmpty {
            try? FileManager.default.removeItem(at: captureDirectory)
            return sessionDirectory.appendingPathComponent("Transcript.txt")
        }
        // If the app closed before `finishRecording` ran, fold every rescued chunk into RecordingMetadata
        // so duration_seconds and ended_at match the full recovered audio.
        if document.recordingEndedAt == nil, !chunks.isEmpty {
            var recording = document.recording ?? RecordingMetadata(recordingID: marker.sessionID.uuidString)
            var timeline = RecordingAudioTimeline()
            for chunk in chunks { timeline.observe(chunk, metadata: &recording) }
            document.recording = recording
        }
        let began = Date()
        Self.log.notice("meeting_transcribe_start session=\(marker.sessionID.uuidString, privacy: .public) chunks=\(chunks.count, privacy: .public) attempt=\(marker.attempts + 1, privacy: .public)")
        do {
            // Assemble audio first so total audio duration is known while models load.
            let sources = MeetingAudioSource.allCases.filter { source in chunks.contains { $0.source == source } }
            var audibleTracks: [(source: MeetingAudioSource, samples: [Float])] = []
            var audioSeconds = 0.0
            var unreadable = 0
            for source in sources {
                try Task.checkCancellation()
                let assembled = MeetingAudioAssembler.samples(for: source, chunks: chunks)
                unreadable += assembled.unreadable
                audioSeconds = max(audioSeconds, Double(assembled.samples.count) / MeetingAudioAssembler.sampleRate)
                // A source that never rose above the noise floor (muted microphone, silent Mac) is not decoded.
                let audible = chunks.contains { $0.source == source && $0.rms >= 0.0015 }
                if audible, assembled.samples.count >= Int(MeetingAudioAssembler.sampleRate / 4) {
                    audibleTracks.append((source, assembled.samples))
                }
            }
            progress(MeetingTranscriptionProgress(fraction: 0, processedAudioSeconds: 0, totalAudioSeconds: audioSeconds, estimatedRemainingSeconds: nil))
            let handoff = await liveUploader?.takeHandoff(sessionID: marker.sessionID)
            var lines: [MeetingAudioSource: [MeetingTranscriptBuilder.Line]] = [:]
            var languages = Set<String>()
            var voices = 0
            var archives: [String] = []
            var usedSpeechModel = engine.speechModelName
            var usedSpeakerModel: String? = nil
            var transcriptionMode = "local"

            if !audibleTracks.isEmpty {
                var recognized: [MeetingAudioSource: MeetingRecognition]? = nil
                if allowCloud, let cloud = cloudProvider, cloud.isCloudEnabled {
                    do {
                        let cloudOutcome = try await transcribeViaCloud(
                            cloud: cloud,
                            localSessionID: marker.sessionID,
                            tracks: audibleTracks,
                            audioSeconds: audioSeconds,
                            handoff: handoff,
                            progress: progress
                        )
                        recognized = cloudOutcome.recognized
                        usedSpeechModel = cloudOutcome.speechModel
                        usedSpeakerModel = cloudOutcome.speakerModel
                        transcriptionMode = "cloud"
                        Self.log.notice("meeting_cloud_transcribe_ok session=\(marker.sessionID.uuidString, privacy: .public) model=\(usedSpeechModel, privacy: .public)")
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        Self.log.error("meeting_cloud_fallback_to_local session=\(marker.sessionID.uuidString, privacy: .public) err=\(String(describing: type(of: error)), privacy: .public)")
                        progress(MeetingTranscriptionProgress(fraction: 0, processedAudioSeconds: 0, totalAudioSeconds: audioSeconds, estimatedRemainingSeconds: nil))
                    }
                } else if let staleID = handoff?.serverSessionID, let cloud = cloudProvider {
                    await cloud.deleteSession(serverSessionID: staleID)
                }

                if recognized == nil {
                    try await engine.load()
                    recognized = try await engine.recognizeTracks(audibleTracks, meetingAudioSeconds: audioSeconds, progress: progress)
                    usedSpeechModel = engine.speechModelName
                    usedSpeakerModel = engine.speakerModelName
                    transcriptionMode = "local"
                }

                for track in audibleTracks {
                    if let recognition = recognized?[track.source] {
                        lines[track.source] = MeetingTranscriptBuilder.attribute(recognition.lines, turns: recognition.turns, source: track.source)
                        languages.formUnion(recognition.languages)
                        voices += Set(recognition.turns.map(\.speaker)).count
                    }
                    if keepAudio {
                        let folder = sessionDirectory.appendingPathComponent("Audio", isDirectory: true)
                        try MeetingSessionStore.privateDirectory(folder)
                        try MeetingAudioAssembler.writeArchive(track.samples, to: folder.appendingPathComponent("\(track.source.rawValue).m4a"))
                        archives.append("\(track.source.rawValue).m4a")
                    }
                }
            } else {
                if let staleID = handoff?.serverSessionID, let cloud = cloudProvider {
                    await cloud.deleteSession(serverSessionID: staleID)
                }
                progress(MeetingTranscriptionProgress(fraction: 1, processedAudioSeconds: audioSeconds, totalAudioSeconds: audioSeconds, estimatedRemainingSeconds: 0))
            }
            try Task.checkCancellation()
            document.segments = MeetingTranscriptBuilder.segments(microphone: lines[.microphone] ?? [], system: lines[.system] ?? [])
            document.transcription = MeetingTranscriptionInfo(
                speechModel: usedSpeechModel,
                speakerModel: voices > 0 ? usedSpeakerModel : nil,
                languages: SpeechLanguagePolicy.filterLanguages(Array(languages)),
                audioSeconds: audioSeconds,
                processingSeconds: Date().timeIntervalSince(began),
                speakerCount: Set(document.segments.compactMap(\.speaker)).count,
                mode: transcriptionMode
            )
            document.model = usedSpeechModel
            document.finishedAt = Date()
            document.recoveredChunkCount = 0
            document.audioFiles = archives.isEmpty ? nil : archives
            if document.recordingEndedAt == nil {
                document.incomplete = true
                document.notes.append("Sunday Voice closed before this recording was stopped. Everything captured up to that moment was transcribed.")
            }
            if unreadable > 0 {
                document.incomplete = true
                document.notes.append("\(unreadable) audio file(s) could not be read and are missing from this transcript.")
            }
            // Text is durable before the only copy of the audio is removed.
            try MeetingSessionStore.writeDocument(document, directory: sessionDirectory)
            cleanCapture(captureDirectory)
            Self.log.notice("meeting_transcribe_done session=\(marker.sessionID.uuidString, privacy: .public) audio_s=\(audioSeconds, privacy: .public) segments=\(document.segments.count, privacy: .public)")
            return sessionDirectory.appendingPathComponent("Transcript.txt")
        } catch {
            // Failure after the commit leaves the staged text and audio for recovery. Never park
            // this recording or increment decode attempts after the successful JSON write.
            if completedDocument(for: marker) != nil { throw error }
            if error is CancellationError || Task.isCancelled {
                Self.log.notice("meeting_transcribe_cancelled session=\(marker.sessionID.uuidString, privacy: .public) preserved=true")
                throw CancellationError()
            }
            // A missing model is a setup state, not a failed attempt.
            if (error as? MeetingEngineError) == .modelMissing { throw error }
            marker.attempts += 1
            Self.log.error("meeting_transcribe_failed session=\(marker.sessionID.uuidString, privacy: .public) attempt=\(marker.attempts, privacy: .public) err=\(String(describing: type(of: error)), privacy: .public)")
            try? MeetingSessionStore.writeMarker(marker, in: captureDirectory)
            if marker.attempts >= Self.maxAttempts {
                Self.log.error("meeting_transcribe_parked session=\(marker.sessionID.uuidString, privacy: .public)")
                try? park(captureDirectory, document: &document, sessionDirectory: sessionDirectory)
            }
            throw error
        }
    }

    /// After repeated failures the audio moves beside the transcript so nothing is lost or retried forever.
    private func park(_ captureDirectory: URL, document: inout MeetingDocument, sessionDirectory: URL) throws {
        let recovery = sessionDirectory.appendingPathComponent("Recovery Audio", isDirectory: true)
        try MeetingSessionStore.privateDirectory(recovery)
        let files = (try? FileManager.default.contentsOfDirectory(at: captureDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != PendingRecording.fileName {
            let target = recovery.appendingPathComponent(file.lastPathComponent)
            if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.moveItem(at: file, to: target) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        let kept = (try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)) ?? []
        document.recoveredChunkCount = kept.filter { $0.pathExtension == "caf" }.count
        document.incomplete = true
        document.finishedAt = Date()
        document.notes.append("This recording could not be transcribed after \(Self.maxAttempts) attempts. Its audio is kept in Recovery Audio.")
        try MeetingSessionStore.writeDocument(document, directory: sessionDirectory)
        try? FileManager.default.removeItem(at: captureDirectory)
    }

    /// Removes kept audio older than the retention window. Transcripts are never touched.
    nonisolated func pruneAudio(olderThan days: Int, now: Date = Date()) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let audio = folder.appendingPathComponent("Audio", isDirectory: true)
            guard let document = MeetingSessionStore.readDocument(in: folder), let finished = document.finishedAt,
                  now.timeIntervalSince(finished) > Double(days) * 86_400,
                  FileManager.default.fileExists(atPath: audio.path) else { continue }
            try? FileManager.default.removeItem(at: audio)
            guard !FileManager.default.fileExists(atPath: audio.path) else { continue }
            var updated = document
            updated.audioFiles = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let json = try? encoder.encode(updated) {
                try? MeetingSessionStore.privateWrite(json, to: folder.appendingPathComponent("Transcript.json"))
            }
        }
    }

    func unload() async { await engine.unload() }

    private struct CloudTranscriptionOutcome {
        var recognized: [MeetingAudioSource: MeetingRecognition]
        var speechModel: String
        var speakerModel: String?
    }

    /// Uploads any remaining ADTS AAC audio for each audible track and runs ElevenLabs Scribe v2
    /// diarized transcription in parallel across tracks. Always cleans up the server session.
    private func transcribeViaCloud(
        cloud: any MeetingCloudTranscribing,
        localSessionID: UUID,
        tracks: [(source: MeetingAudioSource, samples: [Float])],
        audioSeconds: Double,
        handoff: MeetingLiveUploadHandoff?,
        progress: @escaping @Sendable (MeetingTranscriptionProgress) -> Void
    ) async throws -> CloudTranscriptionOutcome {
        // Only reuse the live-uploaded server session when every audible track that uploaded live
        // stayed clean and contiguous; otherwise start a fresh session to avoid partial gaps.
        let canReuseHandoff: Bool = {
            guard let handoff, handoff.serverSessionID != nil else { return false }
            return tracks.allSatisfy { track in
                let st = handoff.tracks[track.source]
                let uploaded = st?.uploadedChunks ?? 0
                if uploaded == 0 { return true }
                return st?.isClean == true && (st?.uploadedSampleCount ?? 0) <= track.samples.count
            }
        }()

        let serverSessionID: String
        if canReuseHandoff, let existingID = handoff?.serverSessionID {
            serverSessionID = existingID
        } else {
            if let staleID = handoff?.serverSessionID {
                await cloud.deleteSession(serverSessionID: staleID)
            }
            serverSessionID = try await cloud.createSession(localSessionID: localSessionID)
        }

        // Upload remaining audio per track (only the tail if live upload covered earlier batches).
        let totalTracks = Double(tracks.count)
        for (idx, track) in tracks.enumerated() {
            try Task.checkCancellation()
            let existingState = canReuseHandoff ? handoff?.tracks[track.source] : nil
            let startSample = existingState?.isClean == true ? (existingState?.uploadedSampleCount ?? 0) : 0
            var nextChunkIndex = existingState?.isClean == true ? (existingState?.uploadedChunks ?? 0) : 0
            let remainingSamples: [Float] = startSample < track.samples.count
                ? (startSample == 0 ? track.samples : Array(track.samples[startSample...]))
                : []

            if !remainingSamples.isEmpty {
                let adts = try await Task.detached { try MeetingADTSAudioEncoder.encode(remainingSamples) }.value
                let slices = MeetingADTSAudioEncoder.splitADTS(adts)
                for (sliceIdx, slice) in slices.enumerated() {
                    try Task.checkCancellation()
                    try await cloud.uploadChunk(
                        serverSessionID: serverSessionID,
                        source: track.source,
                        chunkIndex: nextChunkIndex,
                        data: slice,
                        contentType: "audio/aac"
                    )
                    nextChunkIndex += 1
                    let trackFrac = Double(sliceIdx + 1) / Double(max(1, slices.count))
                    let uploadFraction = 0.05 + 0.25 * ((Double(idx) + trackFrac) / totalTracks)
                    progress(MeetingTranscriptionProgress(
                        fraction: uploadFraction,
                        processedAudioSeconds: audioSeconds * uploadFraction,
                        totalAudioSeconds: audioSeconds,
                        estimatedRemainingSeconds: max(5, audioSeconds / 90.0)
                    ))
                }
            }
            guard nextChunkIndex > 0 else { throw MeetingEngineError.audioFormat }
        }

        progress(MeetingTranscriptionProgress(
            fraction: 0.35,
            processedAudioSeconds: audioSeconds * 0.35,
            totalAudioSeconds: audioSeconds,
            estimatedRemainingSeconds: max(8, audioSeconds / 110.0)
        ))

        // Transcribe microphone & system tracks in parallel via ElevenLabs Scribe v2.
        var recognized: [MeetingAudioSource: MeetingRecognition] = [:]
        var speechModel = "scribe_v2"
        var hasDiarization = false
        do {
            try await withThrowingTaskGroup(of: (MeetingAudioSource, MeetingCloudTrackResult).self) { group in
                for track in tracks {
                    let duration = Double(track.samples.count) / MeetingAudioAssembler.sampleRate
                    group.addTask {
                        let result = try await cloud.transcribeTrack(
                            serverSessionID: serverSessionID,
                            source: track.source,
                            durationSeconds: duration
                        )
                        return (track.source, result)
                    }
                }
                var finishedCount = 0
                for try await (source, result) in group {
                    finishedCount += 1
                    if !result.model.isEmpty { speechModel = result.model }
                    var timedLines: [TimedText] = []
                    var turns: [SpeakerTurn] = []
                    for line in result.lines {
                        let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        timedLines.append(TimedText(
                            startSeconds: line.startSeconds,
                            endSeconds: max(line.startSeconds, line.endSeconds),
                            text: trimmed,
                            voice: line.speakerIndex
                        ))
                        if let speaker = line.speakerIndex {
                            hasDiarization = true
                            turns.append(SpeakerTurn(
                                speaker: speaker,
                                startSeconds: line.startSeconds,
                                endSeconds: max(line.startSeconds, line.endSeconds)
                            ))
                        }
                    }
                    recognized[source] = MeetingRecognition(lines: timedLines, turns: turns, languages: result.languages)
                    let frac = 0.35 + 0.60 * (Double(finishedCount) / totalTracks)
                    progress(MeetingTranscriptionProgress(
                        fraction: frac,
                        processedAudioSeconds: audioSeconds * frac,
                        totalAudioSeconds: audioSeconds,
                        estimatedRemainingSeconds: finishedCount == tracks.count ? 0 : 5
                    ))
                }
            }
            await cloud.deleteSession(serverSessionID: serverSessionID)
        } catch {
            await cloud.deleteSession(serverSessionID: serverSessionID)
            throw error
        }

        progress(MeetingTranscriptionProgress(
            fraction: 1,
            processedAudioSeconds: audioSeconds,
            totalAudioSeconds: audioSeconds,
            estimatedRemainingSeconds: 0
        ))
        return CloudTranscriptionOutcome(
            recognized: recognized,
            speechModel: speechModel,
            speakerModel: hasDiarization ? "scribe_v2_diarize" : nil
        )
    }
}
