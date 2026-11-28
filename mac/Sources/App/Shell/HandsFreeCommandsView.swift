import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HandsFreeCommandsView: View {
    @AppStorage(HandsFreeCommandStore.endWordKey) private var defaultEndWord = HandsFreeCommandStore.defaultEndWord
    @ObservedObject private var bridge = HandsFreeCursorBridge.shared
    @State private var commands = HandsFreeCommandStore.load()
    @State private var creating = false
    @State private var destination = HandsFreeCommand.Destination.cursor
    @State private var chosenApp: URL?
    @State private var link = ""
    @State private var wakePhrase = ""
    @State private var endWord = HandsFreeCommandStore.defaultEndWord
    @State private var error: String?
    @State private var signing = false
    @State private var testingID: UUID?
    @State private var editedEndWords: [UUID: String] = [:]
    @Environment(\.colorScheme) private var scheme

    private var selectedBundleID: String? { chosenApp.flatMap { Bundle(url: $0)?.bundleIdentifier } }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: L("handsfree.command.title")).font(Theme.display(16))
                LabeledContent(L("handsfree.command.defaultEnd")) {
                    TextField(L("handsfree.command.defaultEnd"), text: $defaultEndWord)
                        .textFieldStyle(.roundedBorder)
                }
                Text(verbatim: L("handsfree.command.defaultHint"))
                    .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                ForEach(commands) { command in
                    commandRow(command)
                }
                if creating {
                    Picker(L("handsfree.command.target"), selection: $destination) {
                        ForEach(HandsFreeCommand.Destination.allCases, id: \.self) { target in
                            Text(verbatim: target.title).tag(target)
                        }
                    }
                    if destination != .cursor {
                        Button(chosenApp?.deletingPathExtension().lastPathComponent ?? L("handsfree.command.choose")) {
                            chooseApp()
                        }
                    }
                    if destination == .link {
                        TextField(L("handsfree.command.linkField"), text: $link)
                            .textFieldStyle(.roundedBorder)
                    }
                    LabeledContent(L("handsfree.command.trigger")) {
                        TextField(L("handsfree.command.trigger"), text: $wakePhrase)
                            .textFieldStyle(.roundedBorder)
                    }
                    LabeledContent(L("handsfree.command.end")) {
                        TextField(L("handsfree.command.end"), text: $endWord)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Button(L("handsfree.addShortcutButton")) { createCommand() }
                            .buttonStyle(PrimaryButton())
                            .disabled(signing || draft() == nil)
                        Button(L("keys.cancel")) { creating = false; error = nil }
                        if signing { ProgressView().controlSize(.small) }
                    }
                } else {
                    Button(L("handsfree.command.add")) {
                        wakePhrase = L("handsfree.command.suggestion")
                        endWord = HandsFreeCommandStore.defaultEndWord
                        error = nil
                        creating = true
                    }
                    .buttonStyle(GhostButton())
                    .disabled(signing)
                }
                if let error {
                    Text(verbatim: error).font(Theme.text(12)).foregroundStyle(.red)
                }
            }
        }
        .onAppear { commands = HandsFreeCommandStore.load() }
    }

    private func commandRow(_ command: HandsFreeCommand) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: command.wakePhrase).font(Theme.text(13.5, medium: true))
            Text(verbatim: command.destination.title)
                .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
            HStack {
                Text(verbatim: L("handsfree.command.end")).font(Theme.text(12))
                TextField(L("handsfree.command.end"), text: Binding(
                    get: { editedEndWords[command.id] ?? command.endWord },
                    set: { editedEndWords[command.id] = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveEndWord(for: command) }
                if editedEndWords[command.id] != nil {
                    Button(L("ob.voice.save")) { saveEndWord(for: command) }
                        .buttonStyle(GhostButton())
                }
            }
            Text(verbatim: L("handsfree.command.guide", command.shortcutName))
                .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L("handsfree.addShortcutButton")) { install(command, isNew: false) }
                    .buttonStyle(GhostButton()).disabled(signing)
                Button(L("handsfree.command.openShortcut")) { HandsFreeShortcutInstaller.openEditor(named: command.shortcutName) }
                    .buttonStyle(GhostButton())
                Button(L("handsfree.openSettings")) { NSWorkspace.shared.open(SettingsLink.vocalShortcuts()) }
                    .buttonStyle(GhostButton())
            }
            HStack {
                if testingID == command.id, bridge.livePhase == .listening {
                    Button(L("handsfree.test.stopButton")) { bridge.stopIfActive() }
                        .buttonStyle(GhostButton())
                } else {
                    Button(L("handsfree.test.button")) {
                        testingID = command.id
                        bridge.test(command)
                    }
                    .buttonStyle(GhostButton())
                    .disabled(bridge.livePhase == .listening || bridge.livePhase == .processing)
                }
                if let phase = testSummary(for: command) {
                    Text(verbatim: phase).font(Theme.text(12))
                }
            }
            Text(verbatim: L("handsfree.command.testSafe"))
                .font(Theme.text(11.5)).foregroundStyle(Theme.muted(scheme))
        }
        .padding(.vertical, 6)
    }

    private func saveEndWord(for command: HandsFreeCommand) {
        guard let value = editedEndWords[command.id],
              let updated = HandsFreeCommand(id: command.id, destination: command.destination, bundleID: command.bundleID,
                                              link: command.link, wakePhrase: command.wakePhrase, endWord: value) else {
            error = L("handsfree.command.error")
            return
        }
        let stored = HandsFreeCommandStore.load().map { $0.id == updated.id ? updated : $0 }
        do {
            try HandsFreeCommandStore.save(stored)
            commands = stored
            editedEndWords[command.id] = nil
            error = nil
        } catch {
            self.error = L("handsfree.command.error")
        }
    }

    private func testSummary(for command: HandsFreeCommand) -> String? {
        guard testingID == command.id else { return nil }
        switch bridge.livePhase {
        case .idle: return nil
        case .listening: return L("handsfree.test.listeningBadge")
        case .processing: return L("handsfree.test.processing")
        case .failed(let message): return message
        case .succeeded: return bridge.testTranscript
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { chosenApp = panel.url }
    }

    private func draft() -> HandsFreeCommand? {
        HandsFreeCommand(destination: destination, bundleID: selectedBundleID,
                         link: URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
                         wakePhrase: wakePhrase, endWord: endWord)
    }

    private func createCommand() {
        guard let command = draft() else { return }
        let existing = HandsFreeCommandStore.load().map(\.wakePhrase) + HandsFreeSupport.suggestedPhrases
        guard !existing.contains(where: { $0.caseInsensitiveCompare(command.wakePhrase) == .orderedSame }) else {
            error = L("handsfree.command.conflict")
            return
        }
        install(command, isNew: true)
    }

    private func install(_ command: HandsFreeCommand, isNew: Bool) {
        signing = true
        error = nil
        Task {
            defer { signing = false }
            do {
                let signed = try await HandsFreeShortcutSigner.sign(name: command.shortcutName, actionURL: command.actionURL)
                if isNew {
                    var current = HandsFreeCommandStore.load()
                    current.append(command)
                    try HandsFreeCommandStore.save(current)
                    commands = current
                    creating = false
                }
                if !NSWorkspace.shared.open(signed) { error = L("handsfree.command.error") }
            } catch {
                self.error = L("handsfree.command.error")
            }
        }
    }
}
