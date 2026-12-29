import CohereMLXCore
import Darwin
import Foundation
import MLX

/// Persistent stdio binary-framed IPC helper for Cohere Transcribe 2 on Apple Silicon (MLX).
/// Privacy: never logs audio samples or transcript text.
///
/// Frame wire format (both stdin requests and stdout responses):
///   [4-byte UInt32 little-endian headerLength][headerLength bytes UTF-8 JSON]
///   [4-byte UInt32 little-endian payloadLength][payloadLength bytes raw binary payload]
///
/// For `transcribe`, payload is raw Float32 LE 16 kHz mono PCM samples (0 bytes for other commands).
private struct RPCRequest: Decodable {
    let id: Int
    let op: String
    let modelDir: String?
    let language: String?
    let transcriptMode: String?
    let maxTokens: Int?
}

private struct RPCResponse: Encodable {
    let id: Int
    let ok: Bool
    let error: String?
    let text: String?
    let segments: [CohereTranscriptionSegment]?
    let inferenceMs: Double?
    let loadMs: Double?
    let activeMemoryBytes: Int?
    let peakMemoryBytes: Int?
    let rssBytes: Int?
    let loadedModelDir: String?
}

private func readExact(_ fd: Int32, count: Int) -> Data? {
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

private func writeExact(_ fd: Int32, data: Data) -> Bool {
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

private func readFrame(_ fd: Int32) -> (header: Data, payload: Data)? {
    guard let hdrLenData = readExact(fd, count: 4) else { return nil }
    let hdrLen = Int(hdrLenData.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
    guard hdrLen > 0 && hdrLen <= 16 * 1024 * 1024,
          let hdr = readExact(fd, count: hdrLen),
          let payLenData = readExact(fd, count: 4) else { return nil }
    let payLen = Int(payLenData.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
    guard payLen >= 0 && payLen <= 512 * 1024 * 1024,
          let pay = readExact(fd, count: payLen) else { return nil }
    return (hdr, pay)
}

private func writeFrame(_ fd: Int32, response: RPCResponse) -> Bool {
    guard let json = try? JSONEncoder().encode(response) else { return false }
    var frame = Data(capacity: 8 + json.count)
    var hdrLen = UInt32(json.count).littleEndian
    var payLen = UInt32(0).littleEndian
    withUnsafeBytes(of: &hdrLen) { frame.append(contentsOf: $0) }
    frame.append(json)
    withUnsafeBytes(of: &payLen) { frame.append(contentsOf: $0) }
    return writeExact(fd, data: frame)
}

private func currentRSSBytes() -> Int {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int(info.resident_size) : 0
}

private func parseFloat32LE(_ data: Data) -> [Float] {
    let count = data.count / MemoryLayout<Float>.size
    guard count > 0 else { return [] }
    var out = [Float](repeating: 0, count: count)
    _ = out.withUnsafeMutableBytes { dst in
        data.copyBytes(to: dst, count: count * MemoryLayout<Float>.size)
    }
    return out
}

// Keep Metal buffer cache bounded so memory stays predictable on 16 GB Macs.
Memory.cacheLimit = 256 * 1024 * 1024

// Support direct CLI smoke mode (`--selftest <modelDir> <wav16k> [language] [mode]`) for offline eval benchmarks.
let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.first == "--selftest", cliArgs.count >= 3 {
    let modelDir = URL(fileURLWithPath: cliArgs[1])
    let wavURL = URL(fileURLWithPath: cliArgs[2])
    let language = cliArgs.count >= 4 ? cliArgs[3] : "auto"
    let mode = cliArgs.count >= 5 ? cliArgs[4] : "clean"
    do {
        let t0 = ProcessInfo.processInfo.systemUptime
        let model = try CohereAsrV2Model.load(from: modelDir)
        let loadMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
        let raw = try Data(contentsOf: wavURL)
        guard let range = raw.range(of: Data("data".utf8)), range.upperBound + 4 <= raw.count else {
            fputs("BAD_WAV\n", stderr); exit(2)
        }
        let pcm = raw.subdata(in: (range.upperBound + 4)..<raw.count)
        let sampleCount = pcm.count / 2
        var samples = [Float](repeating: 0, count: sampleCount)
        pcm.withUnsafeBytes { ptr in
            let i16 = ptr.bindMemory(to: Int16.self)
            for i in 0..<sampleCount { samples[i] = Float(i16[i]) / 32768.0 }
        }
        // Warmup + timed run
        _ = try model.transcribe(samples: Array(samples.prefix(min(samples.count, 16_000))), language: language, transcriptMode: mode)
        let result = try model.transcribe(samples: samples, language: language, transcriptMode: mode)
        let payload: [String: Any] = [
            "load_ms": round(loadMs * 10) / 10,
            "inference_ms": round(result.inferenceMs * 10) / 10,
            "active_mb": round(Double(Memory.activeMemory) / (1024 * 1024) * 10) / 10,
            "peak_mb": round(Double(Memory.peakMemory) / (1024 * 1024) * 10) / 10,
            "rss_mb": round(Double(currentRSSBytes()) / (1024 * 1024) * 10) / 10,
            "text": result.text,
        ]
        let out = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        FileHandle.standardOutput.write(out)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    } catch {
        fputs("SELFTEST_ERROR: \(error)\n", stderr)
        exit(1)
    }
}

// Persistent stdio IPC server mode.
var loadedModel: CohereAsrV2Model?
var loadedModelDir: String?

let inFD = FileHandle.standardInput.fileDescriptor
let outFD = FileHandle.standardOutput.fileDescriptor
let decoder = JSONDecoder()

while let (headerData, payload) = readFrame(inFD) {
    guard let req = try? decoder.decode(RPCRequest.self, from: headerData) else {
        _ = writeFrame(outFD, response: RPCResponse(id: -1, ok: false, error: "invalid_request", text: nil, segments: nil, inferenceMs: nil, loadMs: nil, activeMemoryBytes: nil, peakMemoryBytes: nil, rssBytes: nil, loadedModelDir: loadedModelDir))
        continue
    }

    switch req.op {
    case "ping":
        _ = writeFrame(outFD, response: RPCResponse(
            id: req.id, ok: true, error: nil, text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
            activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
            loadedModelDir: loadedModelDir
        ))

    case "load":
        guard let dir = req.modelDir, !dir.isEmpty else {
            _ = writeFrame(outFD, response: RPCResponse(id: req.id, ok: false, error: "missing_model_dir", text: nil, segments: nil, inferenceMs: nil, loadMs: nil, activeMemoryBytes: nil, peakMemoryBytes: nil, rssBytes: nil, loadedModelDir: loadedModelDir))
            continue
        }
        if loadedModel != nil && loadedModelDir == dir {
            _ = writeFrame(outFD, response: RPCResponse(
                id: req.id, ok: true, error: nil, text: nil, segments: nil, inferenceMs: nil, loadMs: 0,
                activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
                loadedModelDir: loadedModelDir
            ))
            continue
        }
        // Unload any previous model cleanly before loading the new one.
        loadedModel = nil
        loadedModelDir = nil
        Memory.clearCache()
        Memory.peakMemory = 0
        do {
            let started = ProcessInfo.processInfo.systemUptime
            let model = try CohereAsrV2Model.load(from: URL(fileURLWithPath: dir))
            let loadMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
            loadedModel = model
            loadedModelDir = dir
            _ = writeFrame(outFD, response: RPCResponse(
                id: req.id, ok: true, error: nil, text: nil, segments: nil, inferenceMs: nil, loadMs: loadMs,
                activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
                loadedModelDir: loadedModelDir
            ))
        } catch {
            loadedModel = nil
            loadedModelDir = nil
            Memory.clearCache()
            _ = writeFrame(outFD, response: RPCResponse(
                id: req.id, ok: false, error: "load_failed:\(String(describing: type(of: error)))", text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
                activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
                loadedModelDir: nil
            ))
        }

    case "transcribe":
        if let dir = req.modelDir, !dir.isEmpty, loadedModelDir != dir {
            loadedModel = nil
            loadedModelDir = nil
            Memory.clearCache()
            do {
                loadedModel = try CohereAsrV2Model.load(from: URL(fileURLWithPath: dir))
                loadedModelDir = dir
            } catch {
                _ = writeFrame(outFD, response: RPCResponse(
                    id: req.id, ok: false, error: "load_failed:\(String(describing: type(of: error)))", text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
                    activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
                    loadedModelDir: nil
                ))
                continue
            }
        }
        guard let model = loadedModel else {
            _ = writeFrame(outFD, response: RPCResponse(id: req.id, ok: false, error: "model_not_loaded", text: nil, segments: nil, inferenceMs: nil, loadMs: nil, activeMemoryBytes: nil, peakMemoryBytes: nil, rssBytes: nil, loadedModelDir: nil))
            continue
        }
        let samples = parseFloat32LE(payload)
        do {
            let result = try model.transcribe(
                samples: samples,
                language: req.language ?? "auto",
                transcriptMode: req.transcriptMode ?? "clean",
                maxTokens: req.maxTokens ?? 1024
            )
            _ = writeFrame(outFD, response: RPCResponse(
                id: req.id, ok: true, error: nil, text: result.text, segments: result.segments,
                inferenceMs: result.inferenceMs, loadMs: nil,
                activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
                loadedModelDir: loadedModelDir
            ))
        } catch {
            _ = writeFrame(outFD, response: RPCResponse(
                id: req.id, ok: false, error: "transcribe_failed:\(String(describing: type(of: error)))", text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
                activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
                loadedModelDir: loadedModelDir
            ))
        }

    case "unload":
        loadedModel = nil
        loadedModelDir = nil
        Memory.clearCache()
        _ = writeFrame(outFD, response: RPCResponse(
            id: req.id, ok: true, error: nil, text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
            activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
            loadedModelDir: nil
        ))

    case "memory":
        _ = writeFrame(outFD, response: RPCResponse(
            id: req.id, ok: true, error: nil, text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
            activeMemoryBytes: Memory.activeMemory, peakMemoryBytes: Memory.peakMemory, rssBytes: currentRSSBytes(),
            loadedModelDir: loadedModelDir
        ))

    case "quit":
        loadedModel = nil
        loadedModelDir = nil
        Memory.clearCache()
        _ = writeFrame(outFD, response: RPCResponse(
            id: req.id, ok: true, error: nil, text: nil, segments: nil, inferenceMs: nil, loadMs: nil,
            activeMemoryBytes: 0, peakMemoryBytes: 0, rssBytes: currentRSSBytes(),
            loadedModelDir: nil
        ))
        exit(0)

    default:
        _ = writeFrame(outFD, response: RPCResponse(id: req.id, ok: false, error: "unknown_op", text: nil, segments: nil, inferenceMs: nil, loadMs: nil, activeMemoryBytes: nil, peakMemoryBytes: nil, rssBytes: nil, loadedModelDir: loadedModelDir))
    }
}
