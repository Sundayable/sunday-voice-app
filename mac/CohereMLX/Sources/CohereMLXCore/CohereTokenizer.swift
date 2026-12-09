import Foundation

/// Minimal HuggingFace `tokenizer.json` decoder + special-token lookup for Cohere Transcribe 2.
/// Supports SentencePiece metaspace (`▁` -> space) and `<0xXX>` byte-fallback decoding with zero external deps.
public final class CohereTokenizer: Sendable {
    public enum TokenizerError: Error {
        case invalidFile
        case missingSpecialToken(String)
    }

    private let idToPiece: [String]
    private let specialIDs: Set<Int>
    private let specialContentToID: [String: Int]

    public init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Any] else {
            throw TokenizerError.invalidFile
        }

        var maxID = 0
        for (_, v) in vocab {
            if let id = v as? Int, id > maxID { maxID = id }
        }
        let added = (root["added_tokens"] as? [[String: Any]]) ?? []
        var specials = Set<Int>()
        var contentToID: [String: Int] = [:]
        for item in added {
            if let id = item["id"] as? Int, let content = item["content"] as? String {
                if id > maxID { maxID = id }
                contentToID[content] = id
                if (item["special"] as? Bool) == true {
                    specials.insert(id)
                }
            }
        }

        var table = [String](repeating: "", count: maxID + 1)
        for (piece, v) in vocab {
            if let id = v as? Int, id >= 0 && id < table.count {
                table[id] = piece
            }
        }
        for item in added {
            if let id = item["id"] as? Int, let content = item["content"] as? String, id >= 0 && id < table.count {
                table[id] = content
            }
        }

        self.idToPiece = table
        self.specialIDs = specials
        self.specialContentToID = contentToID
    }

    public func tokenID(for special: String) throws -> Int {
        guard let id = specialContentToID[special] else {
            throw TokenizerError.missingSpecialToken(special)
        }
        return id
    }

    public static let supportedLanguages: Set<String> = [
        "auto", "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"
    ]

    public func promptTokens(decoderStartTokenID: Int, language: String, transcriptMode: String) throws -> [Int] {
        let lang = language.isEmpty ? "auto" : language.lowercased()
        let mode = transcriptMode == "verbatim" ? "verbatim" : "clean"
        let langTag = lang == "auto" ? "unklang" : (Self.supportedLanguages.contains(lang) ? lang : "unklang")
        return try [
            decoderStartTokenID,
            tokenID(for: "<|startofcontext|>"),
            tokenID(for: "<|startoftranscript|>"),
            tokenID(for: "<|pnc|>"),
            tokenID(for: "<|\(mode)|>"),
            tokenID(for: "<|\(langTag)|>"),
        ]
    }

    /// Decodes generated token IDs matching `Replace("▁" -> " ") -> ByteFallback -> Fuse -> Strip(leading 1 space)`.
    public func decode(_ tokenIDs: [Int], skipSpecialTokens: Bool = true) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokenIDs.count * 4)

        for id in tokenIDs {
            guard id >= 0 && id < idToPiece.count else { continue }
            if skipSpecialTokens && specialIDs.contains(id) { continue }
            let piece = idToPiece[id]
            if let byteVal = Self.parseByteFallback(piece) {
                bytes.append(byteVal)
            } else {
                let replaced = piece.replacingOccurrences(of: "▁", with: " ")
                bytes.append(contentsOf: replaced.utf8)
            }
        }

        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix(" ") {
            text.removeFirst()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseByteFallback(_ piece: String) -> UInt8? {
        guard piece.count == 6,
              piece.hasPrefix("<0x"),
              piece.hasSuffix(">") else { return nil }
        let hexStart = piece.index(piece.startIndex, offsetBy: 3)
        let hexEnd = piece.index(piece.startIndex, offsetBy: 5)
        return UInt8(piece[hexStart..<hexEnd], radix: 16)
    }
}
