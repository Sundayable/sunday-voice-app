import AppKit
import CryptoKit
import DictationEngine
import SwiftUI

/// Content-free breadcrumbs. Audio, clipboard text, document contents, tokens and OS-wide logs
/// never enter this log. Content history has a separate consent-gated server endpoint.
@MainActor
final class Diagnostics: ObservableObject {
    let auth: AuthService
    let api: APIClient
    private var owner: String?
    private var lines: [String] = []
    private var ids: [String] = []
    private var directory: URL?
    private var observer: NSObjectProtocol?
    private var settings: [String: String] = [:]
    private var delivered: Set<String> = []
    private let breadcrumbWriter = DispatchQueue(label: "SundayVoice.diagnostic-storage", qos: .utility)
    private let settingKeys = ["soundsEnabled", "useRecentContext", "keepTranscriptOnClipboard", "openAtLogin", "tidyShortcuts", "triggers", "uiLanguage"]
    init(auth: AuthService, api: APIClient) { self.auth = auth; self.api = api }
    /// Offline local dictation: no dictation event and no dictation text leaves the Mac.
    static func uploadsEvent(_ name: String, localDictation: Bool) -> Bool {
        // Mic restarts are local breadcrumbs, outside the server's event allowlist.
        name != "mic_silent_restart" && !(localDictation && name.hasPrefix("dictation_"))
    }
    static func uploadsDeliveredText(localDictation: Bool) -> Bool { !localDictation }
    var metadata: [String: Any] { ["app_version": AppVersion.header, "os_version": ProcessInfo.processInfo.operatingSystemVersionString] }

    /// Content-free sanitized log snapshot for explicit user-consented feedback attachment (works even signed out).
    var sanitizedLogsSnapshot: String {
        lines.joined(separator: "\n")
    }

    func beginLocalBreadcrumbs() {
        guard directory == nil else { return }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SundayVoice/Diagnostics/anonymous", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        directory = root
        loadBreadcrumbs(from: root)
    }

    private func loadBreadcrumbs(from root: URL) {
        if let data = try? Data(contentsOf: root.appendingPathComponent("breadcrumbs.jsonl")), data.count <= 128_000,
           let text = String(data: data, encoding: .utf8) {
            lines = text.split(separator: "\n").map(String.init).filter { line in
                guard let data = line.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let at = object["at"] as? Double else { return false }
                return at > Date().timeIntervalSince1970 - 7 * 86400
            }.suffix(150).map { $0 }
        }
    }

    func begin() {
        guard auth.isSignedIn, let user = auth.user, owner != user.id else { return }
        reset(); owner = user.id
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SundayVoice/Diagnostics/\(user.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        directory = root
        loadBreadcrumbs(from: root)
        settings = settingSnapshot()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.changedSettings() }
        }
        event(DiagnosticEvent("app_launch"))
        Task { await captureCrashes() }
    }
    func reset() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil; owner = nil; lines = []; ids = []; delivered = []; directory = nil
    }
    private func settingSnapshot() -> [String: String] {
        Dictionary(uniqueKeysWithValues: settingKeys.map { ($0, String(describing: UserDefaults.standard.object(forKey: $0))) })
    }
    private func changedSettings() {
        let next = settingSnapshot()
        for key in settingKeys where next[key] != settings[key] { event(DiagnosticEvent("settings_change"), extra: ["setting": key]) }
        settings = next
    }
    static func metadataPayload(for event: DiagnosticEvent, base: [String: Any], extra: [String: Any] = [:]) -> [String: Any] {
        var meta = base.merging(extra) { _, new in new }
        if let value = event.durationMS { meta["duration_ms"] = value }
        if let value = event.latencyMS { meta["latency_ms"] = value }
        if let value = event.errorCode { meta["error_code"] = String(value.prefix(100)) }
        if let value = event.outcome { meta["outcome"] = String(value.prefix(64)) }
        if let value = event.mode { meta["mode"] = String(value.prefix(32)) }
        if let value = event.appBundleID { meta["app_bundle_id"] = String(value.prefix(120)) }
        return meta
    }
    func event(_ event: DiagnosticEvent, extra: [String: Any] = [:]) {
        let meta = Self.metadataPayload(for: event, base: metadata, extra: extra)
        var body: [String: Any] = ["id": UUID().uuidString, "name": event.name, "metadata": meta]
        if let id = event.turnID {
            body["turn_id"] = id
            if !ids.contains(id) { ids.append(id); ids = Array(ids.suffix(20)) }
        }
        if directory == nil { beginLocalBreadcrumbs() }
        breadcrumb(body)
        guard auth.isSignedIn, owner == auth.user?.id else { return }
        // Offline local dictation promises no network for a dictation: keep its events on this Mac.
        guard Self.uploadsEvent(event.name, localDictation: Prefs.localDictationEnabled) else { return }
        let owner = self.owner
        Task {
            guard self.owner == owner, auth.isSignedIn else { return }
            try? await api.sendDiagnostic("api/events", body: body)
            if event.name == "dictation_fail" || event.name == "client_error" {
                try? await submit(id: UUID().uuidString, kind: "error", description: event.errorCode ?? "dictation_failed")
            }
        }
    }
    func delivery(_ record: DeliveryRecord) {
        // Server history only for signed-in cloud dictation; offline local dictation text never leaves the Mac.
        guard auth.isSignedIn, owner == auth.user?.id, !record.isDiagnostic,
              Self.uploadsDeliveredText(localDictation: Prefs.localDictationEnabled) else { return }
        let meta = metadata.merging(["mode": record.mode.rawValue, "app_bundle_id": record.bundleID ?? "unknown", "outcome": record.outcome.rawValue]) { _, new in new }
        let owner = self.owner
        Task {
            guard self.owner == owner else { return }
            try? await api.sendDiagnostic("api/history", body: ["id": record.id, "turn_id": record.id, "kind": "delivery", "text": record.text, "metadata": meta])
        }
        delivered.insert(record.id)
        if delivered.count > 200 { delivered = Set(ids) }
    }
    private func breadcrumb(_ body: [String: Any]) {
        guard let directory else { return }
        var object = body; object["at"] = Date().timeIntervalSince1970
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), let line = String(data: data, encoding: .utf8) else { return }
        lines.append(line); lines = Array(lines.suffix(150))
        let file = directory.appendingPathComponent("breadcrumbs.jsonl")
        let snapshot = Data(lines.joined(separator: "\n").suffix(64_000).utf8)
        breadcrumbWriter.async {
            try? snapshot.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
    func submit(id: String, kind: String = "bug", description: String, logs: String? = nil) async throws {
        guard auth.isSignedIn, owner == auth.user?.id else { throw AuthError.signedOut }
        try await api.sendDiagnostic("api/reports", body: ["id": id, "kind": kind, "description": description,
            "logs": logs ?? lines.joined(separator: "\n"), "dictation_ids": ids, "metadata": metadata])
    }
    private func captureCrashes() async {
        guard let owner, let directory else { return }
        let marker = directory.appendingPathComponent("crash-since")
        // First consent never uploads older sessions or any other app's crash reports.
        guard let value = try? String(contentsOf: marker, encoding: .utf8), let since = Double(value) else {
            try? String(Date().timeIntervalSince1970).write(to: marker, atomically: true, encoding: .utf8); return
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        var latest = since
        for file in files.filter({ $0.pathExtension == "ips" && $0.lastPathComponent.hasPrefix(AppIdentity.name) }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).suffix(10) {
            guard self.owner == owner, auth.isSignedIn, let attrs = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let date = attrs.contentModificationDate, date.timeIntervalSince1970 > since, date > Date().addingTimeInterval(-7 * 86400),
                  (attrs.fileSize ?? 0) < 2_000_000, let data = try? Data(contentsOf: file),
                  let summary = CrashSummary.extract(data, bundleID: Bundle.main.bundleIdentifier ?? "") else { continue }
            do {
                try await submit(id: CrashSummary.identifier(data), kind: "crash", description: "macOS crash report", logs: summary)
                latest = max(latest, date.timeIntervalSince1970)
            } catch { return }
        }
        try? String(latest).write(to: marker, atomically: true, encoding: .utf8)
    }
}

enum CrashSummary {
    static func identifier(_ data: Data) -> String {
        let bytes = Array(SHA256.hash(data: data).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString
    }
    static func extract(_ data: Data, bundleID: String) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let body = text.firstIndex(of: "\n").map { String(text[text.index(after: $0)...]) } ?? text
        guard let bytes = body.data(using: .utf8), let report = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let bundle = report["bundleInfo"] as? [String: Any], bundle["CFBundleIdentifier"] as? String == bundleID else { return nil }
        let exception = report["exception"] as? [String: Any] ?? [:]
        var result: [String] = []
        for key in ["type", "signal"] { if let value = exception[key] as? String, value.range(of: "^[A-Z0-9_]+$", options: .regularExpression) != nil { result.append("\(key)=\(value)") } }
        for thread in (report["threads"] as? [[String: Any]] ?? []).filter({ $0["triggered"] as? Bool == true }) {
            for frame in (thread["frames"] as? [[String: Any]] ?? []).prefix(40) {
                if let symbol = frame["symbol"] as? String, symbol.count < 250, symbol.range(of: "^[A-Za-z0-9_.$:() <>+,-]+$", options: .regularExpression) != nil { result.append(symbol) }
            }
        }
        return result.isEmpty ? "crash_no_symbols" : result.joined(separator: "\n")
    }
}

struct BugReportView: View {
    @ObservedObject var diagnostics: Diagnostics
    var localMode: Bool = true
    @State private var category: FeedbackClient.Category = .bug
    @State private var description = ""
    @State private var email = ""
    @State private var attachLogs = false
    @State private var sending = false
    @State private var sent = false
    @State private var failure: String? = nil
    @State private var id = UUID().uuidString.lowercased()
    @Environment(\.colorScheme) private var scheme

    private var canSend: Bool {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return !sending && !sent && trimmed.count >= 3 && trimmed.count <= 5_000
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: L("feedback.title")).font(Theme.display(24))
            Text(verbatim: L("feedback.subtitle"))
                .font(Theme.text(13)).foregroundStyle(Theme.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)

            Picker("", selection: $category) {
                Text(verbatim: L("feedback.category.bug")).tag(FeedbackClient.Category.bug)
                Text(verbatim: L("feedback.category.feedback")).tag(FeedbackClient.Category.feedback)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(sending || sent)

            TextEditor(text: $description)
                .font(Theme.text(13.5))
                .frame(minHeight: 140)
                .border(.secondary.opacity(0.3))
                .disabled(sending || sent)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: L("feedback.emailLabel")).font(Theme.text(12, medium: true)).foregroundStyle(Theme.muted(scheme))
                TextField(L("feedback.emailPlaceholder"), text: $email)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.text(13))
                    .disabled(sending || sent)
            }

            Toggle(isOn: $attachLogs) {
                Text(verbatim: L("feedback.attachLogs"))
                    .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
            .disabled(sending || sent)

            if sent {
                Label {
                    Text(verbatim: L("feedback.sent")).font(Theme.text(13, medium: true))
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .foregroundStyle(Theme.state(scheme))
            }
            if let failure {
                Text(verbatim: failure).font(Theme.text(12.5)).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button(sending ? L("feedback.sending") : L("feedback.send")) {
                    sending = true; failure = nil
                    let currentEmail = email
                    let currentLogs = attachLogs ? diagnostics.sanitizedLogsSnapshot : nil
                    let includeLogs = attachLogs
                    Task {
                        do {
                            let token = try? await diagnostics.auth.accessToken()
                            try await FeedbackClient.shared.submit(
                                id: id,
                                category: category,
                                message: description,
                                contactEmail: currentEmail.isEmpty ? nil : currentEmail,
                                attachLogs: includeLogs,
                                logs: currentLogs,
                                localMode: localMode,
                                bearerToken: token
                            )
                            sent = true
                        } catch FeedbackError.invalidEmail {
                            failure = L("feedback.invalidEmail")
                        } catch {
                            failure = L("feedback.failed")
                        }
                        sending = false
                    }
                }
                .buttonStyle(PrimaryButton())
                .disabled(!canSend)
            }
        }
        .padding(28)
        .frame(width: 560, height: 510)
        .onAppear {
            if email.isEmpty, let userEmail = diagnostics.auth.user?.email {
                email = userEmail
            }
        }
    }
}
