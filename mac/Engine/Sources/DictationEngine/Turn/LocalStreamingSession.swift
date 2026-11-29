import Foundation

/// Pause-aware PCM chunker for Free Local Mode streaming dictation (24 kHz mono Int16 = 48,000 B/s).
/// Short turns (< `minChunkSeconds`) stay intact as one chunk. Long turns split at natural pauses
/// (`pauseQuietSeconds` below `quietAmplitudeThreshold`) or at the lowest-energy valley near
/// `maxChunkSeconds`, so WhisperKit transcribes finished phrases while the user keeps speaking.
public struct LocalStreamingChunker: Sendable {
    public static let bytesPerSecond = 48_000
    public static let minimumTailBytes = 4_800 // 0.1 s

    public var minChunkBytes: Int
    public var maxChunkBytes: Int
    public var pauseQuietBytes: Int
    public var quietAmplitudeThreshold: Double
    public var valleySearchBytes: Int

    private var buffer = Data()
    private var quietBytes = 0
    private(set) var committedCount = 0

    public init(
        minChunkSeconds: Double = 10.0,
        maxChunkSeconds: Double = 22.0,
        pauseQuietSeconds: Double = 0.30,
        quietAmplitudeThreshold: Double = 140.0,
        valleySearchSeconds: Double = 3.0
    ) {
        self.minChunkBytes = max(Self.minimumTailBytes, Self.alignEven(Int(minChunkSeconds * Double(Self.bytesPerSecond))))
        self.maxChunkBytes = max(self.minChunkBytes, Self.alignEven(Int(maxChunkSeconds * Double(Self.bytesPerSecond))))
        self.pauseQuietBytes = max(2_400, Self.alignEven(Int(pauseQuietSeconds * Double(Self.bytesPerSecond))))
        self.quietAmplitudeThreshold = quietAmplitudeThreshold
        self.valleySearchBytes = max(2_400, Self.alignEven(Int(valleySearchSeconds * Double(Self.bytesPerSecond))))
    }

    public var bufferedBytes: Int { buffer.count }

    /// Appends live 24 kHz mono Int16 PCM and returns zero or more ready-to-transcribe chunks.
    public mutating func append(_ pcm: Data) -> [Data] {
        guard !pcm.isEmpty else { return [] }
        var emitted: [Data] = []
        // Process in 50 ms (2,400 byte) slices so pause detection and hard-cap boundaries stay exact
        // even when large buffered blocks arrive at once.
        let step = 2_400
        var offset = 0
        while offset < pcm.count {
            let end = min(pcm.count, offset + step)
            let slice = pcm.subdata(in: offset..<end)
            offset = end
            buffer.append(slice)
            if Self.meanAbsAmplitude(slice) < quietAmplitudeThreshold {
                quietBytes += slice.count
            } else {
                quietBytes = 0
            }

            if buffer.count >= minChunkBytes && quietBytes >= pauseQuietBytes {
                emitted.append(buffer)
                buffer = Data()
                quietBytes = 0
                committedCount += 1
            } else if buffer.count >= maxChunkBytes {
                let splitAt = Self.lowestEnergySplitOffset(in: buffer, searchTailBytes: min(valleySearchBytes, buffer.count - minChunkBytes / 2))
                let head = buffer.subdata(in: 0..<splitAt)
                let tail = splitAt < buffer.count ? buffer.subdata(in: splitAt..<buffer.count) : Data()
                if !head.isEmpty {
                    emitted.append(head)
                    committedCount += 1
                }
                buffer = tail
                quietBytes = 0
            }
        }
        return emitted
    }

    /// Flushes any remaining tail audio on key release.
    /// Tiny (< 0.1 s) trailing silence after already-committed chunks is dropped so WhisperKit
    /// does not spend a full encoder pass on release noise.
    public mutating func finish() -> Data? {
        defer { buffer = Data(); quietBytes = 0 }
        guard !buffer.isEmpty else { return nil }
        if committedCount > 0 && buffer.count < Self.minimumTailBytes {
            return nil
        }
        return buffer
    }

    static func meanAbsAmplitude(_ pcm: Data) -> Double {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        return pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            var sum = 0.0
            for i in 0..<count { sum += Double(abs(Int(samples[i]))) }
            return sum / Double(count)
        }
    }

    /// Finds the midpoint of the quietest 50 ms frame inside the trailing `searchTailBytes` window.
    static func lowestEnergySplitOffset(in pcm: Data, searchTailBytes: Int) -> Int {
        let total = alignEven(pcm.count)
        let frame = 2_400 // 50 ms @ 24 kHz Int16 mono
        guard searchTailBytes >= frame, total > frame else { return total }
        let start = max(0, alignEven(total - searchTailBytes))
        var bestOffset = total
        var bestEnergy = Double.greatestFiniteMagnitude
        var pos = start
        while pos + frame <= total {
            let energy = meanAbsAmplitude(pcm.subdata(in: pos..<(pos + frame)))
            if energy < bestEnergy {
                bestEnergy = energy
                bestOffset = alignEven(pos + frame / 2)
            }
            pos += frame
        }
        return max(frame, min(total, bestOffset))
    }

    private static func alignEven(_ n: Int) -> Int { n & ~1 }
}

/// Manages background FIFO local ASR for chunks committed while the user is still speaking,
/// so on key release only the short tail chunk remains to be transcribed.
@MainActor
final class LocalStreamingSession {
    private let transcriber: LocalDictationTranscriber
    private let mode: DictationMode
    private let promptTermsProvider: () -> [String]
    private var chunker: LocalStreamingChunker
    private var queuedChunks: [Data] = []
    private var completedTexts: [String] = []
    private var completedCount = 0
    private var totalEnqueued = 0
    private var sealed = false
    private var cancelled = false
    private var firstError: Error?
    private var drainTask: Task<Void, Never>?
    private var onProgress: ((Double) -> Void)?
    private(set) var committedMidSpeechCount = 0

    init(
        transcriber: LocalDictationTranscriber,
        mode: DictationMode,
        chunker: LocalStreamingChunker = LocalStreamingChunker(),
        promptTermsProvider: @escaping () -> [String]
    ) {
        self.transcriber = transcriber
        self.mode = mode
        self.chunker = chunker
        self.promptTermsProvider = promptTermsProvider
    }

    var hasCommittedMidSpeech: Bool { committedMidSpeechCount > 0 }

    func append(_ pcm: Data) {
        guard !sealed, !cancelled else { return }
        let ready = chunker.append(pcm)
        guard !ready.isEmpty else { return }
        for chunk in ready {
            committedMidSpeechCount += 1
            enqueue(chunk)
        }
    }

    /// Seals the stream on key release and immediately schedules the remaining tail chunk.
    func seal(extraTail: Data = Data()) {
        guard !sealed, !cancelled else { return }
        if !extraTail.isEmpty {
            let ready = chunker.append(extraTail)
            for chunk in ready {
                committedMidSpeechCount += 1
                enqueue(chunk)
            }
        }
        sealed = true
        if let tail = chunker.finish(), hasCommittedMidSpeech {
            enqueue(tail)
        }
    }

    func cancel() {
        cancelled = true
        queuedChunks.removeAll()
        drainTask?.cancel()
        drainTask = nil
    }

    /// Waits for all committed mid-speech chunks and the final tail chunk to finish, returning the joined transcript.
    func finish(onProgress: ((Double) -> Void)? = nil) async throws -> String {
        if !sealed { seal() }
        self.onProgress = onProgress
        emitProgress()
        while let task = drainTask {
            await task.value
            await Task.yield()
        }
        if cancelled || Task.isCancelled { throw CancellationError() }
        if let firstError { throw firstError }
        return completedTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func enqueue(_ chunk: Data) {
        queuedChunks.append(chunk)
        totalEnqueued += 1
        emitProgress()
        guard drainTask == nil else { return }
        drainTask = Task { @MainActor [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        defer { drainTask = nil }
        while !cancelled, !Task.isCancelled, !queuedChunks.isEmpty {
            let chunk = queuedChunks.removeFirst()
            if firstError != nil { continue }
            let terms = promptTermsProvider()
            do {
                let text = try await transcriber.transcribe(pcm24kMono: chunk, mode: mode, promptTerms: terms)
                guard !cancelled, !Task.isCancelled else { return }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    completedTexts.append(text)
                }
                completedCount += 1
                emitProgress()
            } catch is CancellationError {
                return
            } catch {
                firstError = error
                queuedChunks.removeAll()
                return
            }
        }
    }

    private func emitProgress() {
        guard sealed, totalEnqueued > 0 else { return }
        onProgress?(Double(completedCount) / Double(totalEnqueued))
    }
}
