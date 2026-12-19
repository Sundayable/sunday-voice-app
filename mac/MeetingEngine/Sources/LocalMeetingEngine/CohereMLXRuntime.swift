import Darwin
import Foundation
import OSLog

public struct CohereRuntimeSegment: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct CohereRecognitionResult: Equatable, Sendable {
    public let text: String
    public let segments: [CohereRuntimeSegment]
    public let inferenceMs: Double

    public init(text: String, segments: [CohereRuntimeSegment] = [], inferenceMs: Double = 0) {
        self.text = text
        self.segments = segments
        self.inferenceMs = inferenceMs
    }
}

public struct CohereRuntimeMemoryStats: Equatable, Sendable {
    public let activeMemoryBytes: Int
    public let peakMemoryBytes: Int
    public let rssBytes: Int
    public let loadedVariant: CohereModelVariant?

    public init(activeMemoryBytes: Int = 0, peakMemoryBytes: Int = 0, rssBytes: Int = 0, loadedVariant: CohereModelVariant? = nil) {
        self.activeMemoryBytes = activeMemoryBytes
        self.peakMemoryBytes = peakMemoryBytes
        self.rssBytes = rssBytes
        self.loadedVariant = loadedVariant
    }
}

public enum CohereRuntimeError: LocalizedError, Equatable, Sendable {
    case unsupportedArchitecture
    case helperNotFound
    case helperCrashed
    case protocolError(String)
    case remoteError(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture:
            return "Cohere MLX runtime requires Apple Silicon."
        case .helperNotFound:
            return "The Cohere MLX helper binary is missing from the app bundle."
        case .helperCrashed:
            return "The local Cohere MLX runtime exited unexpectedly."
        case .protocolError(let msg):
            return "Local Cohere runtime protocol error (\(msg))."
        case .remoteError(let msg):
            return "Local Cohere inference error (\(msg))."
        }
    }
}

/// Abstract inference client so dictation and meetings share one runtime in production
/// and unit tests can inject deterministic fake runtimes without Metal/GPU hardware.
public protocol CohereInferenceClient: Sendable {
    var isSupportedHardware: Bool { get }
    func load(variant: CohereModelVariant, modelDirectory: URL) async throws -> CohereRuntimeMemoryStats
    func transcribe(
        samples16k: [Float],
        variant: CohereModelVariant,
        modelDirectory: URL,
        language: String,
        transcriptMode: String,
        maxTokens: Int
    ) async throws -> CohereRecognitionResult
    func unload(terminateProcess: Bool) async
    func memoryStats() async -> CohereRuntimeMemoryStats
}

public extension CohereInferenceClient {
    func unload() async { await unload(terminateProcess: false) }
}

/// Single shared MLX runtime actor used by BOTH Free Local dictation and Meetings.
/// Runs the arm64-only `SundayVoiceCohereMLX` helper over binary-framed stdio IPC:
/// - Keeps Universal (arm64 + x86_64) app compatibility without linking MLX on Intel.
/// - Shares one loaded model instance across dictation & meetings (zero duplicate RAM).
/// - Guarantees full OS RAM reclaim when unloading the 2.57 GB 2B model after a meeting.
/// - Never logs audio samples or transcript text.
public actor CohereMLXRuntime: CohereInferenceClient {
    public static let shared = CohereMLXRuntime()
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ca.sundayable.sunday-voice", category: "cohere-mlx")

    public static var isCurrentArchitectureSupported: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    public nonisolated let isSupportedHardware: Bool
    private let helperURLProvider: @Sendable () -> URL?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var nextRequestID = 1
    private var loadedVariant: CohereModelVariant?
    private var loadedModelDir: URL?

    public init(
        supportedHardware: Bool = CohereMLXRuntime.isCurrentArchitectureSupported,
        helperURLProvider: @escaping @Sendable () -> URL? = { CohereMLXRuntime.defaultHelperURL() }
    ) {
        self.isSupportedHardware = supportedHardware
        self.helperURLProvider = helperURLProvider
    }

    /// Resolves `SundayVoiceCohereMLX` inside the app bundle (`Contents/Helpers/`) or beside the current executable.
    public nonisolated static func defaultHelperURL() -> URL? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["SUNDAY_VOICE_COHERE_HELPER"],
           !override.isEmpty,
           fm.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }
        let bundle = Bundle.main.bundleURL
        let candidates = [
            bundle.appendingPathComponent("Contents/Helpers/SundayVoiceCohereMLX"),
            bundle.appendingPathComponent("Contents/MacOS/SundayVoiceCohereMLX"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("SundayVoiceCohereMLX"),
        ].compactMap { $0 }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    public func currentLoadedVariant() -> CohereModelVariant? {
        loadedVariant
    }

    public func load(variant: CohereModelVariant, modelDirectory: URL) async throws -> CohereRuntimeMemoryStats {
        guard isSupportedHardware else { throw CohereRuntimeError.unsupportedArchitecture }
        try ensureRunning()
        if loadedVariant == variant && loadedModelDir == modelDirectory {
            return await memoryStats()
        }
        let resp = try sendRPC(
            RPCRequest(id: allocateID(), op: "load", modelDir: modelDirectory.path, language: nil, transcriptMode: nil, maxTokens: nil),
            payload: Data()
        )
        guard resp.ok else {
            throw CohereRuntimeError.remoteError(resp.error ?? "load_failed")
        }
        loadedVariant = variant
        loadedModelDir = modelDirectory
        if let ms = resp.loadMs {
            Self.log.info("cohere_model_loaded variant=\(variant.rawValue, privacy: .public) load_ms=\(ms, privacy: .public) rss_mb=\(Double(resp.rssBytes ?? 0) / 1_048_576.0, privacy: .public)")
        }
        return CohereRuntimeMemoryStats(
            activeMemoryBytes: resp.activeMemoryBytes ?? 0,
            peakMemoryBytes: resp.peakMemoryBytes ?? 0,
            rssBytes: resp.rssBytes ?? 0,
            loadedVariant: variant
        )
    }

    public func transcribe(
        samples16k: [Float],
        variant: CohereModelVariant,
        modelDirectory: URL,
        language: String = "auto",
        transcriptMode: String = "clean",
        maxTokens: Int = 1024
    ) async throws -> CohereRecognitionResult {
        guard isSupportedHardware else { throw CohereRuntimeError.unsupportedArchitecture }
        guard !samples16k.isEmpty else { return CohereRecognitionResult(text: "") }
        try ensureRunning()

        let payload = samples16k.withUnsafeBufferPointer { Data(buffer: $0) }
        let req = RPCRequest(
            id: allocateID(),
            op: "transcribe",
            modelDir: modelDirectory.path,
            language: language,
            transcriptMode: transcriptMode,
            maxTokens: maxTokens
        )
        let resp = try sendRPC(req, payload: payload)
        guard resp.ok else {
            throw CohereRuntimeError.remoteError(resp.error ?? "transcribe_failed")
        }
        loadedVariant = variant
        loadedModelDir = modelDirectory
        return CohereRecognitionResult(
            text: resp.text ?? "",
            segments: resp.segments ?? [],
            inferenceMs: resp.inferenceMs ?? 0
        )
    }

    /// Unloads the active model weights. Pass `terminateProcess: true` (e.g. after 2B post-meeting pass)
    /// to release 100% of Metal and OS resident memory immediately.
    public func unload(terminateProcess: Bool = false) async {
        defer {
            loadedVariant = nil
            loadedModelDir = nil
        }
        guard let proc = process, proc.isRunning else {
            cleanupProcess()
            return
        }
        if terminateProcess {
            _ = try? sendRPC(
                RPCRequest(id: allocateID(), op: "quit", modelDir: nil, language: nil, transcriptMode: nil, maxTokens: nil),
                payload: Data()
            )
            cleanupProcess()
            Self.log.info("cohere_runtime_terminated_for_memory_reclaim")
        } else {
            _ = try? sendRPC(
                RPCRequest(id: allocateID(), op: "unload", modelDir: nil, language: nil, transcriptMode: nil, maxTokens: nil),
                payload: Data()
            )
            Self.log.info("cohere_model_unloaded")
        }
    }

    public func memoryStats() async -> CohereRuntimeMemoryStats {
        guard let proc = process, proc.isRunning else {
            return CohereRuntimeMemoryStats(loadedVariant: nil)
        }
        guard let resp = try? sendRPC(
            RPCRequest(id: allocateID(), op: "memory", modelDir: nil, language: nil, transcriptMode: nil, maxTokens: nil),
            payload: Data()
        ), resp.ok else {
            return CohereRuntimeMemoryStats(loadedVariant: loadedVariant)
        }
        return CohereRuntimeMemoryStats(
            activeMemoryBytes: resp.activeMemoryBytes ?? 0,
            peakMemoryBytes: resp.peakMemoryBytes ?? 0,
            rssBytes: resp.rssBytes ?? 0,
            loadedVariant: loadedVariant
        )
    }

    // MARK: - Helper Lifecycle & Wire Framing

    private struct RPCRequest: Encodable {
        let id: Int
        let op: String
        let modelDir: String?
        let language: String?
        let transcriptMode: String?
        let maxTokens: Int?
    }

    private struct RPCResponse: Decodable {
        let id: Int
        let ok: Bool
        let error: String?
        let text: String?
        let segments: [CohereRuntimeSegment]?
        let inferenceMs: Double?
        let loadMs: Double?
        let activeMemoryBytes: Int?
        let peakMemoryBytes: Int?
        let rssBytes: Int?
    }

    private func allocateID() -> Int {
        defer { nextRequestID += 1 }
        return nextRequestID
    }

    private func ensureRunning() throws {
        if let proc = process, proc.isRunning { return }
        cleanupProcess()
        guard let helperURL = helperURLProvider() else {
            throw CohereRuntimeError.helperNotFound
        }
        let proc = Process()
        proc.executableURL = helperURL
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
    }

    private func cleanupProcess() {
        if let proc = process {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }
        try? stdinPipe?.fileHandleForWriting.close()
        try? stdoutPipe?.fileHandleForReading.close()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        loadedVariant = nil
        loadedModelDir = nil
    }

    private func sendRPC(_ request: RPCRequest, payload: Data) throws -> RPCResponse {
        guard let inFD = stdinPipe?.fileHandleForWriting.fileDescriptor,
              let outFD = stdoutPipe?.fileHandleForReading.fileDescriptor else {
            cleanupProcess()
            throw CohereRuntimeError.helperCrashed
        }
        let headerData = try JSONEncoder().encode(request)
        var frame = Data(capacity: 8 + headerData.count + payload.count)
        var hdrLen = UInt32(headerData.count).littleEndian
        var payLen = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &hdrLen) { frame.append(contentsOf: $0) }
        frame.append(headerData)
        withUnsafeBytes(of: &payLen) { frame.append(contentsOf: $0) }
        frame.append(payload)

        guard Self.writeExact(inFD, data: frame),
              let (respHeader, _) = Self.readFrame(outFD) else {
            cleanupProcess()
            throw CohereRuntimeError.helperCrashed
        }
        do {
            return try JSONDecoder().decode(RPCResponse.self, from: respHeader)
        } catch {
            cleanupProcess()
            throw CohereRuntimeError.protocolError("decode_failed")
        }
    }

    private static func writeExact(_ fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    private static func readExact(_ fd: Int32, count: Int) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var data = Data(count: count)
        var offset = 0
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
        return ok ? data : nil
    }

    private static func readFrame(_ fd: Int32) -> (header: Data, payload: Data)? {
        guard let hdrLenData = readExact(fd, count: 4) else { return nil }
        let hdrLen = Int(hdrLenData.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        guard hdrLen > 0 && hdrLen <= 16 * 1024 * 1024,
              let hdr = readExact(fd, count: hdrLen),
              let payLenData = readExact(fd, count: 4) else { return nil }
        let payLen = Int(payLenData.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        guard payLen >= 0 && payLen <= 64 * 1024 * 1024,
              let pay = readExact(fd, count: payLen) else { return nil }
        return (hdr, pay)
    }
}
