import CryptoKit
import Foundation

/// Supported Cohere Transcribe 2 MLX quantized model variants (Apache 2.0).
public enum CohereModelVariant: String, Codable, CaseIterable, Sendable {
    case nano8Bit = "cohere-transcribe-2.0-nano-8bit"
    case full2B8Bit = "cohere-transcribe-2.0-8bit"

    public var displayName: String {
        switch self {
        case .nano8Bit: return "Cohere Transcribe 2 Nano (8-bit)"
        case .full2B8Bit: return "Cohere Transcribe 2 2B (8-bit)"
        }
    }

    public var huggingFaceRepo: String {
        switch self {
        case .nano8Bit: return "mlx-community/cohere-transcribe-2.0-nano-8bit"
        case .full2B8Bit: return "mlx-community/cohere-transcribe-2.0-8bit"
        }
    }

    public var pinnedRevision: String {
        switch self {
        case .nano8Bit: return "a672c2ff33b580749bd81473b4526a1a0b021e9f"
        case .full2B8Bit: return "062c60e1cbad7fdb2591235b569fb8ba6b709f8b"
        }
    }

    public var approximateDownloadLabel: String {
        switch self {
        case .nano8Bit: return "565 MB"
        case .full2B8Bit: return "2.57 GB"
        }
    }

    /// Minimum free disk space required before starting an explicit download (model + atomic staging headroom).
    public var minimumFreeDiskBytes: Int64 {
        switch self {
        case .nano8Bit: return 1_200_000_000
        case .full2B8Bit: return 3_800_000_000
        }
    }

    public var files: [CohereModelFileSpec] {
        switch self {
        case .nano8Bit:
            return [
                CohereModelFileSpec(
                    name: "config.json",
                    expectedBytes: 2_422,
                    sha256: "1d19bb6e8606415cc7471971fc8dd9fb06793167c2205a926584f1e98a73bc59"
                ),
                CohereModelFileSpec(
                    name: "processor_config.json",
                    expectedBytes: 1_187,
                    sha256: "c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773"
                ),
                CohereModelFileSpec(
                    name: "tokenizer.json",
                    expectedBytes: 1_816_684,
                    sha256: "e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5"
                ),
                CohereModelFileSpec(
                    name: "model.safetensors",
                    expectedBytes: 564_756_357,
                    sha256: "f2f6c7d47702ff49b4b17d94f1876d92e136d6abfd74cc2364ddf0769764790f"
                ),
            ]
        case .full2B8Bit:
            return [
                CohereModelFileSpec(
                    name: "config.json",
                    expectedBytes: 2_424,
                    sha256: "9f549dacb6e740d85d5ff8900cd0fc68d8388a8265a18f78f19a1a20018370ed"
                ),
                CohereModelFileSpec(
                    name: "processor_config.json",
                    expectedBytes: 1_187,
                    sha256: "c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773"
                ),
                CohereModelFileSpec(
                    name: "tokenizer.json",
                    expectedBytes: 1_816_684,
                    sha256: "e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5"
                ),
                CohereModelFileSpec(
                    name: "model.safetensors",
                    expectedBytes: 2_567_665_059,
                    sha256: "e9b0b6e871d69f3a79567a335775d1db33cf88c5cfec6f90f2f0f2bdb43f8571"
                ),
            ]
        }
    }

    public var totalExpectedBytes: Int64 {
        files.reduce(0) { $0 + $1.expectedBytes }
    }

    public func downloadURL(for file: CohereModelFileSpec) -> URL {
        URL(string: "https://huggingface.co/\(huggingFaceRepo)/resolve/\(pinnedRevision)/\(file.name)")!
    }
}

public struct CohereModelFileSpec: Equatable, Sendable {
    public let name: String
    public let expectedBytes: Int64
    public let sha256: String

    public init(name: String, expectedBytes: Int64, sha256: String) {
        self.name = name
        self.expectedBytes = expectedBytes
        self.sha256 = sha256
    }
}

/// User preference for Free Local Mode dictation on macOS.
public enum LocalDictationEnginePreference: String, Codable, CaseIterable, Sendable {
    /// Apple Silicon: Cohere Transcribe 2 Nano (8-bit) when downloaded, else WhisperKit. Intel: WhisperKit.
    case automatic
    /// Apple Silicon: prefer Cohere Transcribe 2 Nano (8-bit), with automatic WhisperKit fallback.
    case cohereNano
    /// Always use WhisperKit large-v3-turbo CoreML.
    case whisperKit
}

/// User preference for local meeting transcription on macOS.
public enum MeetingEnginePreference: String, Codable, CaseIterable, Sendable {
    /// Default on Intel Macs and default until user opts into Cohere on Apple Silicon.
    case whisperKit
    /// Apple Silicon opt-in: Cohere Transcribe 2 Nano (8-bit) live preview + post-meeting pass + SpeakerKit.
    case cohereNano
    /// Apple Silicon opt-in: Nano (8-bit) live preview + 2B (8-bit) high-accuracy post-meeting batch pass + SpeakerKit.
    case cohereNanoAnd2B

    public var usesCohere: Bool {
        self == .cohereNano || self == .cohereNanoAnd2B
    }

    public var uses2BPostMeetingPass: Bool {
        self == .cohereNanoAnd2B
    }
}

/// Manages checksum-verified Cohere MLX model files under Application Support.
public struct CohereModelStore: Sendable {
    public struct ReadyManifest: Codable, Equatable, Sendable {
        public let variant: String
        public let revision: String
        public let checksums: [String: String]
        public let verifiedAt: Date
    }

    public let rootDirectory: URL

    public init(rootDirectory: URL? = nil) {
        self.rootDirectory = rootDirectory ?? Self.defaultRootDirectory
    }

    public static var defaultRootDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let folder = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "SundayVoice.dev" : "SundayVoice"
        return support.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("CohereModels", isDirectory: true)
    }

    public func modelDirectory(for variant: CohereModelVariant) -> URL {
        rootDirectory.appendingPathComponent(variant.rawValue, isDirectory: true)
    }

    public func manifestURL(for variant: CohereModelVariant) -> URL {
        modelDirectory(for: variant).appendingPathComponent("ready.json")
    }

    /// Fast readiness check (manifest matches pinned revision & expected SHA-256 table, and every file
    /// exists on disk with its exact expected byte length).
    public func readyModelURL(for variant: CohereModelVariant) -> URL? {
        let dir = modelDirectory(for: variant)
        guard let data = try? Data(contentsOf: manifestURL(for: variant)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(ReadyManifest.self, from: data),
              manifest.variant == variant.rawValue,
              manifest.revision == variant.pinnedRevision else {
            return nil
        }
        let fm = FileManager.default
        for spec in variant.files {
            guard manifest.checksums[spec.name] == spec.sha256 else { return nil }
            let fileURL = dir.appendingPathComponent(spec.name).resolvingSymlinksInPath()
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size == spec.expectedBytes else {
                return nil
            }
        }
        return dir
    }

    public func isAvailable(_ variant: CohereModelVariant) -> Bool {
        readyModelURL(for: variant) != nil
    }

    /// Full streaming SHA-256 verification of every required model file on disk.
    public func verifyChecksums(for variant: CohereModelVariant) -> Bool {
        let dir = modelDirectory(for: variant)
        for spec in variant.files {
            let fileURL = dir.appendingPathComponent(spec.name)
            guard let digest = try? Self.sha256Hex(of: fileURL), digest == spec.sha256 else {
                return false
            }
        }
        return true
    }

    /// Computes streaming SHA-256 hex digest without loading multi-GB files into memory.
    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 4 * 1024 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `ready.json` after every file has been checksum-verified.
    public func writeVerifiedManifest(for variant: CohereModelVariant) throws {
        var checksums: [String: String] = [:]
        for spec in variant.files { checksums[spec.name] = spec.sha256 }
        let manifest = ReadyManifest(
            variant: variant.rawValue,
            revision: variant.pinnedRevision,
            checksums: checksums,
            verifiedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try MeetingSessionStore.privateWrite(data, to: manifestURL(for: variant))
    }

    /// Removes a downloaded model variant cleanly to reclaim disk space.
    public func removeModel(_ variant: CohereModelVariant) throws {
        let dir = modelDirectory(for: variant)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}
