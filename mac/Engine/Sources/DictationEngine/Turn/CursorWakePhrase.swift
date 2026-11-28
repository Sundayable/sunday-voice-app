import Foundation

/// Phrases recognized only at the beginning of a Vocal Shortcuts cursor turn.
struct CursorWakePhrase: Codable, Equatable, Sendable {
    private static let variants = #"(?:(?:hey|hay|헤\s*이|해\s*이)[\s,，-]*(?:sunday|sundae|[선썬]\s*[데대]\s*이))"#
    private static let separators = #"\s,.!?…:;，。！？：；、—–\-"#

    let custom: String?
    let endWord: String?

    init(custom: String? = nil, endWord: String? = nil) {
        let phrase = custom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.custom = !phrase.isEmpty && phrase.count <= 120 ? phrase : nil
        let end = endWord?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.endWord = !end.isEmpty && end.count <= 120 ? end : nil
    }

    func strip(from text: String) -> String {
        let customPattern = custom?.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
        let end = [Self.variants, customPattern].compactMap { $0 }.compactMap { phrase in
            let pattern = #"^\s*(?:["'“‘](?:\#(phrase))[\#(Self.separators)]*["'”’]|(?:\#(phrase)))(?=$|[\#(Self.separators)])[\#(Self.separators)]*"#
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive])?.upperBound
        }.max()
        return end.map { String(text[$0...]) } ?? text
    }
}
