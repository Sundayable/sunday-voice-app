import Foundation

public enum CohereModelDownloadError: LocalizedError, Equatable, Sendable {
    case unsupportedArchitecture
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case httpStatus(Int, file: String)
    case checksumMismatch(file: String)
    case sizeMismatch(file: String, expected: Int64, actual: Int64)
    case networkFailure(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture:
            return "Cohere Transcribe 2 (MLX) requires an Apple Silicon Mac. WhisperKit remains active on Intel Macs."
        case .insufficientDiskSpace(let available, let required):
            let availGB = String(format: "%.1f", max(0, Double(available) / 1_000_000_000))
            let reqGB = String(format: "%.1f", Double(required) / 1_000_000_000)
            return "Not enough disk space for the Cohere speech model (\(availGB) GB free, \(reqGB) GB needed)."
        case .httpStatus(let code, let file):
            return "Download failed for \(file) (HTTP \(code))."
        case .checksumMismatch(let file):
            return "Downloaded model file \(file) failed SHA-256 verification and was discarded."
        case .sizeMismatch(let file, _, _):
            return "Downloaded model file \(file) had an unexpected size and was discarded."
        case .networkFailure(let reason):
            return "Model download did not finish (\(reason))."
        }
    }
}

/// Explicit-setup-only, checksum-verified downloader for Cohere Transcribe 2 MLX models.
/// Never touches the network on initialization or during dictation/meetings.
public actor CohereModelDownloader {
    public typealias FileFetcher = @Sendable (URL, URL, @escaping @Sendable (Int64, Int64) -> Void) async throws -> Void
    public typealias DiskSpaceProvider = @Sendable (URL) -> Int64?

    public nonisolated let store: CohereModelStore
    private let isAppleSilicon: Bool
    private let diskSpaceProvider: DiskSpaceProvider
    private let fetcher: FileFetcher

    public init(
        store: CohereModelStore = CohereModelStore(),
        isAppleSilicon: Bool = CohereMLXRuntime.isCurrentArchitectureSupported,
        diskSpaceProvider: @escaping DiskSpaceProvider = { CohereModelDownloader.availableDiskSpaceBytes(at: $0) },
        fetcher: FileFetcher? = nil
    ) {
        self.store = store
        self.isAppleSilicon = isAppleSilicon
        self.diskSpaceProvider = diskSpaceProvider
        self.fetcher = fetcher ?? { remote, dest, progress in
            try await CohereModelDownloader.defaultDownloadFile(from: remote, to: dest, onProgress: progress)
        }
    }

    public nonisolated static func availableDiskSpaceBytes(at url: URL) -> Int64? {
        var dir = url
        while !FileManager.default.fileExists(atPath: dir.path) {
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        guard let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = values.volumeAvailableCapacity {
            return Int64(basic)
        }
        return nil
    }

    /// Downloads and SHA-256 verifies every file for `variant` into Application Support.
    /// Only call from an explicit user setup action.
    @discardableResult
    public func download(
        variant: CohereModelVariant,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard isAppleSilicon else {
            throw CohereModelDownloadError.unsupportedArchitecture
        }
        if let existing = store.readyModelURL(for: variant), store.verifyChecksums(for: variant) {
            progress(1)
            return existing
        }

        if let free = diskSpaceProvider(store.rootDirectory), free < variant.minimumFreeDiskBytes {
            throw CohereModelDownloadError.insufficientDiskSpace(
                availableBytes: free,
                requiredBytes: variant.minimumFreeDiskBytes
            )
        }

        let dir = store.modelDirectory(for: variant)
        try MeetingSessionStore.privateDirectory(store.rootDirectory)
        try MeetingSessionStore.privateDirectory(dir)

        let totalBytes = max(Int64(1), variant.totalExpectedBytes)
        var completedBytes: Int64 = 0
        progress(0)

        for spec in variant.files {
            try Task.checkCancellation()
            let dest = dir.appendingPathComponent(spec.name)
            // Skip already-present file only if exact size AND SHA-256 already match.
            if FileManager.default.fileExists(atPath: dest.path),
               let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value,
               size == spec.expectedBytes,
               (try? CohereModelStore.sha256Hex(of: dest)) == spec.sha256 {
                completedBytes += spec.expectedBytes
                progress(min(0.98, Double(completedBytes) / Double(totalBytes)))
                continue
            }

            let part = dir.appendingPathComponent("\(spec.name).part.\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: part) }

            let baseDone = completedBytes
            let remote = variant.downloadURL(for: spec)
            try await fetcher(remote, part) { written, _ in
                let current = min(spec.expectedBytes, max(0, written))
                let fraction = Double(baseDone + current) / Double(totalBytes)
                progress(min(0.96, max(0, fraction)))
            }
            try Task.checkCancellation()

            let attrs = try FileManager.default.attributesOfItem(atPath: part.path)
            let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            guard actualSize == spec.expectedBytes else {
                throw CohereModelDownloadError.sizeMismatch(file: spec.name, expected: spec.expectedBytes, actual: actualSize)
            }

            let actualHash = try CohereModelStore.sha256Hex(of: part)
            guard actualHash == spec.sha256 else {
                throw CohereModelDownloadError.checksumMismatch(file: spec.name)
            }

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: part.path)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: part, to: dest)
            completedBytes += spec.expectedBytes
            progress(min(0.98, Double(completedBytes) / Double(totalBytes)))
        }

        try store.writeVerifiedManifest(for: variant)
        guard let ready = store.readyModelURL(for: variant) else {
            throw CohereModelDownloadError.networkFailure("manifest_verification_failed")
        }
        progress(1)
        return ready
    }

    private static func defaultDownloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let delegate = StreamingDownloadDelegate(destinationURL: destinationURL, onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.downloadTask(with: remoteURL)
        try await withTaskCancellationHandler {
            try await delegate.awaitCompletion(starting: task)
        } onCancel: {
            task.cancel()
        }
    }
}

private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var moveError: Error?

    init(destinationURL: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
    }

    func awaitCompletion(starting task: URLSessionDownloadTask) async throws {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            self.continuation = cont
            lock.unlock()
            task.resume()
        }
    }

    private func complete(_ result: Result<Void, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            moveError = CohereModelDownloadError.httpStatus(http.statusCode, file: destinationURL.lastPathComponent)
            return
        }
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
        } catch {
            moveError = CohereModelDownloadError.networkFailure(String(describing: type(of: error)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let moveError {
            complete(.failure(moveError))
        } else if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                complete(.failure(CancellationError()))
            } else {
                complete(.failure(CohereModelDownloadError.networkFailure((error as NSError).domain)))
            }
        } else {
            complete(.success(()))
        }
    }
}
