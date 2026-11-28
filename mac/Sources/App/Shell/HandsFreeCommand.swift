import AppKit
import Foundation

struct HandsFreeCommand: Codable, Equatable, Identifiable, Sendable {
    enum Destination: String, Codable, CaseIterable, Sendable {
        case cursor, app, link

        var title: String { L("handsfree.command.\(rawValue)") }
    }

    let id: UUID
    let destination: Destination
    let bundleID: String?
    let link: URL?
    let wakePhrase: String
    let endWord: String

    init?(id: UUID = UUID(), destination: Destination, bundleID: String?, link: URL?, wakePhrase: String, endWord: String) {
        let wakePhrase = wakePhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let endWord = endWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wakePhrase.isEmpty, wakePhrase.count <= 120, !endWord.isEmpty, endWord.count <= 120 else { return nil }
        guard destination == .cursor || (bundleID?.isEmpty == false && bundleID != AppIdentity.bundleID) else { return nil }
        guard destination != .link || Self.isAllowedLink(link) else { return nil }
        self.id = id
        self.destination = destination
        self.bundleID = destination == .cursor ? nil : bundleID
        self.link = destination == .link ? link : nil
        self.wakePhrase = wakePhrase
        self.endWord = endWord
    }

    var shortcutName: String { L("handsfree.command.shortcutName", String(id.uuidString.prefix(8))) }
    var actionURL: URL { URL(string: "\(AppIdentity.urlScheme)://wake/command/\(id.uuidString.lowercased())")! }

    static func id(in url: URL) -> UUID? {
        guard url.scheme == AppIdentity.urlScheme, url.host == "wake" else { return nil }
        let parts = url.pathComponents
        guard parts.count == 3, parts[1] == "command" else { return nil }
        return UUID(uuidString: parts[2])
    }

    private static func isAllowedLink(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), url.user == nil, url.password == nil else { return false }
        let prohibited = [AppIdentity.urlScheme.lowercased(), "file", "data", "javascript", "shortcuts", "tel", "sms", "mailto"]
        return !prohibited.contains(scheme) && !scheme.hasPrefix("x-apple-") &&
            (scheme != "https" && scheme != "http" || url.host != nil)
    }
}

enum HandsFreeCommandStore {
    static let storageKey = "handsFreeCommands"
    static let endWordKey = "handsFreeDefaultEndWord"
    static let defaultEndWord = "입력완료"

    static func load(defaults: UserDefaults = .standard) -> [HandsFreeCommand] {
        guard let data = defaults.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([HandsFreeCommand].self, from: data)) ?? []
    }

    static func save(_ commands: [HandsFreeCommand], defaults: UserDefaults = .standard) throws {
        try defaults.set(JSONEncoder().encode(commands), forKey: storageKey)
    }

    static var configuredDefaultEndWord: String? {
        let value = UserDefaults.standard.string(forKey: endWordKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
}

enum HandsFreeShortcutSigner {
    static func workflow(for url: URL) throws -> Data {
        let workflow: [String: Any] = [
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowClientVersion": "2605.0.5",
            "WFWorkflowIcon": ["WFWorkflowIconStartColor": 4274264319, "WFWorkflowIconGlyphNumber": 59780],
            "WFWorkflowActions": [[
                "WFWorkflowActionIdentifier": "is.workflow.actions.openurl",
                "WFWorkflowActionParameters": ["WFInput": url.absoluteString]
            ]],
            "WFWorkflowInputContentItemClasses": [],
            "WFWorkflowOutputContentItemClasses": [],
            "WFWorkflowImportQuestions": [],
            "WFWorkflowHasShortcutInputVariables": false
        ]
        return try PropertyListSerialization.data(fromPropertyList: workflow, format: .binary, options: 0)
    }

    static func sign(name: String, actionURL: URL) async throws -> URL {
        let data = try workflow(for: actionURL)
        return try await Task.detached(priority: .utility) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let input = directory.appendingPathComponent("unsigned.shortcut")
            let output = directory.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-") + ".shortcut")
            var signed = false
            defer {
                if signed { try? FileManager.default.removeItem(at: input) }
                else { try? FileManager.default.removeItem(at: directory) }
            }
            try data.write(to: input, options: .atomic)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            task.arguments = ["sign", "--mode", "anyone", "--input", input.path, "--output", output.path]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run()
            let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: timeout)
            task.waitUntilExit()
            timeout.cancel()
            guard task.terminationStatus == 0, FileManager.default.fileExists(atPath: output.path) else {
                throw CocoaError(.fileWriteUnknown)
            }
            signed = true
            return output
        }.value
    }
}
