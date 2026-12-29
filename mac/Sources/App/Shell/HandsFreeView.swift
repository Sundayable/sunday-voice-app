import AppKit
import SwiftUI
import DictationEngine

/// Settings › "음성으로 시작·전송 / Hands-free" (macOS 15+ Apple Silicon only; hidden on macOS 14 and Intel).
/// Clearly framed as an Advanced · Optional setup (keys/mouse + Send by voice remains the primary path).
/// Guides users through:
///   1) 1-click "Add Shortcut" (opens bundled Apple-signed `.shortcut`, auto-detects install via `shortcuts list`),
///   2) "Open Vocal Shortcuts" → pick the installed shortcut under Shortcuts,
///   3) Say "Hey Sunday" / "헤이 선데이" 3 times,
///   4) Live "Test it" check + Troubleshooting ("막히면?").
struct HandsFreePane: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var bridge = HandsFreeCursorBridge.shared
    var onOpenKeys: (() -> Void)? = nil

    @State private var copiedPhrase: String?
    @State private var copiedURL = false
    @State private var shortcutOpenError = false
    @State private var showTroubleshooting = false
    @Environment(\.colorScheme) private var scheme

    private var openVocalShortcuts: () -> Void = {
        NSWorkspace.shared.open(SettingsLink.vocalShortcuts())
    }

    init(model: OnboardingModel, onOpenKeys: (() -> Void)? = nil, openVocalShortcuts: (() -> Void)? = nil) {
        self.model = model
        self.onOpenKeys = onOpenKeys
        if let openVocalShortcuts { self.openVocalShortcuts = openVocalShortcuts }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: L("handsfree.title")).font(Theme.display(26))
                ModeBadge(kind: .advancedOptional)
                ModeBadge(kind: .freeAndPro)
                Spacer(minLength: 4)
            }
            Text(verbatim: L("handsfree.subtitle"))
                .font(Theme.text(13.5)).foregroundStyle(Theme.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)

            // Primary-path reassurance banner: keys/mouse + Send by voice is the main path
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "keyboard")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.text(scheme))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: L("handsfree.advancedNote"))
                        .font(Theme.text(12.5)).foregroundStyle(Theme.text(scheme).opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                    if let onOpenKeys {
                        Button(L("handsfree.openKeysLink")) { onOpenKeys() }
                            .buttonStyle(.link)
                            .font(Theme.text(12, medium: true))
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.well(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.rule(scheme), lineWidth: 1))

            HandsFreeCommandsView()

            // 3-step guided setup with real KO/EN screenshots
            Card(highlighted: true) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(verbatim: L("handsfree.steps.title")).font(Theme.display(16))

                    // STEP 1: One-click "Add Shortcut"
                    VStack(alignment: .leading, spacing: 10) {
                        HandsFreeStepHeader(
                            number: "1",
                            title: L("handsfree.step1.title"),
                            bodyText: L("handsfree.step1.body"),
                            done: bridge.isShortcutInstalled
                        )
                        HStack(spacing: 10) {
                            Button(L("handsfree.addShortcutButton")) {
                                shortcutOpenError = !HandsFreeShortcutInstaller.openOneClickInstaller()
                            }
                            .buttonStyle(PrimaryButton())
                            if bridge.isShortcutInstalled {
                                Chip(text: L("handsfree.shortcutAdded"), ok: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 34)
                        if shortcutOpenError {
                            Text(verbatim: L("handsfree.shortcutOpenError"))
                                .font(Theme.text(11.5)).foregroundStyle(.red)
                                .padding(.leading, 34)
                        }
                        Button(L("handsfree.command.openShortcut")) {
                            HandsFreeShortcutInstaller.openInstalledDefaultEditor()
                        }
                        .buttonStyle(GhostButton())
                        .padding(.leading, 34)
                        .disabled(!bridge.isShortcutInstalled)
                        Text(verbatim: L("handsfree.command.approval"))
                            .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                            .padding(.leading, 34)
                        HandsFreeGuideImage(step: 1)
                            .padding(.leading, 34)
                    }

                    Rectangle().fill(Theme.rule(scheme)).frame(height: 1)

                    // STEP 2: Open Vocal Shortcuts and pick the added shortcut
                    VStack(alignment: .leading, spacing: 10) {
                        HandsFreeStepHeader(
                            number: "2",
                            title: L("handsfree.step2.title"),
                            bodyText: L("handsfree.step2.body", HandsFreeShortcutInstaller.preferredShortcutName()),
                            done: false
                        )
                        HStack(spacing: 10) {
                            Button(L("handsfree.openSettings")) {
                                openVocalShortcuts()
                            }
                            .buttonStyle(PrimaryButton())
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 34)
                        HandsFreeGuideImage(step: 2)
                            .padding(.leading, 34)
                    }

                    Rectangle().fill(Theme.rule(scheme)).frame(height: 1)

                    // STEP 3: Train wake phrase 3 times + copyable phrase chips
                    VStack(alignment: .leading, spacing: 10) {
                        HandsFreeStepHeader(
                            number: "3",
                            title: L("handsfree.step3.title"),
                            bodyText: L("handsfree.step3.body"),
                            done: false
                        )
                        HStack(spacing: 8) {
                            ForEach(HandsFreeSupport.suggestedPhrases, id: \.self) { phrase in
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(phrase, forType: .string)
                                    copiedPhrase = phrase
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: copiedPhrase == phrase ? "checkmark.circle.fill" : "waveform")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(copiedPhrase == phrase ? Theme.state(scheme) : Theme.muted(scheme))
                                        Text(verbatim: phrase).font(Theme.text(12.5, medium: true))
                                    }
                                    .padding(.horizontal, 11).padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.well(scheme)))
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(
                                        copiedPhrase == phrase ? Theme.state(scheme) : Theme.rule(scheme), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 34)
                        if let copiedPhrase {
                            Text(verbatim: L("handsfree.phrases.copied", copiedPhrase))
                                .font(Theme.text(11.5, medium: true))
                                .foregroundStyle(Theme.state(scheme))
                                .padding(.leading, 34)
                        }
                        HandsFreeGuideImage(step: 3)
                            .padding(.leading, 34)
                    }
                }
            }

            // STEP 4: Interactive live "Test it / 테스트하기" card
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(verbatim: L("handsfree.test.title")).font(Theme.display(16))
                        Spacer()
                        testStatusChip
                    }
                    Text(verbatim: L("handsfree.test.body"))
                        .font(Theme.text(12.5)).foregroundStyle(Theme.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)

                    if case .listening = bridge.livePhase {
                        HStack(spacing: 10) {
                            Circle().fill(.red).frame(width: 8, height: 8)
                            Text(verbatim: L("handsfree.test.listeningHint"))
                                .font(Theme.text(12.5, medium: true))
                            Spacer()
                            // Compact live mic bar
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Theme.rule(scheme))
                                    Capsule().fill(Theme.state(scheme))
                                        .frame(width: max(6, g.size.width * CGFloat(min(1, max(0, bridge.liveLevel * 5)))))
                                }
                            }
                            .frame(width: 68, height: 6)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.well(scheme)))
                    } else if case .processing = bridge.livePhase {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(verbatim: L("handsfree.test.processing"))
                                .font(Theme.text(12.5, medium: true))
                        }
                    } else if case .succeeded = bridge.livePhase {
                        Label {
                            Text(verbatim: L("handsfree.test.successNote"))
                                .font(Theme.text(12.5, medium: true))
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                        }
                        .foregroundStyle(Theme.state(scheme))
                    } else if case .failed(let message) = bridge.livePhase {
                        Label {
                            Text(verbatim: message)
                                .font(Theme.text(12, medium: true))
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .foregroundStyle(.red)
                    }

                    TextEditor(text: $bridge.testTranscript)
                        .font(Theme.text(13))
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .frame(height: 82)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.well(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(
                            testBoxBorderColor,
                            lineWidth: bridge.livePhase == .listening || bridge.livePhase == .succeeded ? 1.5 : 1))
                        .overlay(alignment: .topLeading) {
                            if bridge.testTranscript.isEmpty {
                                Text(verbatim: L("handsfree.test.placeholder"))
                                    .font(Theme.text(12.5)).foregroundStyle(Theme.muted(scheme))
                                    .padding(.horizontal, 14).padding(.vertical, 12)
                                    .allowsHitTesting(false)
                            }
                        }

                    HStack(spacing: 10) {
                        if case .listening = bridge.livePhase {
                            Button(L("handsfree.test.stopButton")) {
                                bridge.stopIfActive()
                            }
                            .buttonStyle(GhostButton())
                        } else {
                            Button(L("handsfree.test.button")) {
                                bridge.isTestArmed = true
                                bridge.trigger(source: "settings_test")
                            }
                            .buttonStyle(PrimaryButton())
                        }
                        if !bridge.testTranscript.isEmpty || bridge.lastTriggeredAt != nil || bridge.livePhase != .idle {
                            Button(L("handsfree.test.clear")) {
                                bridge.resetTest()
                            }
                            .buttonStyle(GhostButton())
                        }
                        Spacer(minLength: 0)
                        if let onOpenKeys {
                            Button(L("handsfree.openSendByVoice")) {
                                onOpenKeys()
                            }
                            .buttonStyle(.link)
                            .font(Theme.text(12, medium: true))
                        }
                    }
                }
            }

            // Troubleshooting ("막히면?")
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { showTroubleshooting.toggle() }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .bold))
                                .rotationEffect(.degrees(showTroubleshooting ? 90 : 0))
                            Text(verbatim: L("handsfree.troubleshoot.title"))
                                .font(Theme.display(15))
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showTroubleshooting {
                        VStack(alignment: .leading, spacing: 10) {
                            troubleshootItem(L("handsfree.troubleshoot.q1"), L("handsfree.troubleshoot.a1"))
                            troubleshootItem(L("handsfree.troubleshoot.q2"), L("handsfree.troubleshoot.a2"))
                            troubleshootItem(L("handsfree.troubleshoot.q3"), L("handsfree.troubleshoot.a3"))
                            troubleshootItem(L("handsfree.troubleshoot.q4"), L("handsfree.troubleshoot.a4"))

                            // Manual URL fallback tucked neatly inside troubleshooting
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: L("handsfree.troubleshoot.manualURLTitle"))
                                    .font(Theme.text(11.5, medium: true))
                                    .foregroundStyle(Theme.muted(scheme))
                                HStack(spacing: 8) {
                                    Text(verbatim: HandsFreeSupport.cursorWakeURLString)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Theme.muted(scheme))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .padding(.horizontal, 8).padding(.vertical, 5)
                                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.well(scheme)))
                                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.rule(scheme), lineWidth: 1))
                                    Button(copiedURL ? L("handsfree.urlCopied") : L("handsfree.copyURL")) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(HandsFreeSupport.cursorWakeURLString, forType: .string)
                                        copiedURL = true
                                    }
                                    .buttonStyle(GhostButton())
                                    Spacer(minLength: 0)
                                }
                            }
                            .padding(.top, 2)
                        }
                        .padding(.top, 2)
                    }
                }
            }

            // Privacy & on-device reassurance note
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.state(scheme))
                    .padding(.top, 1)
                Text(verbatim: L("handsfree.privacyNote"))
                    .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: 560, alignment: .leading)
        .onAppear {
            bridge.isTestArmed = true
        }
        .onDisappear {
            bridge.isTestArmed = false
        }
        .task {
            // Auto-detect when the user clicks "Add Shortcut" in macOS Shortcuts (polls every 1.5s while visible).
            while !Task.isCancelled {
                let installed = await HandsFreeShortcutInstaller.checkInstalled()
                if bridge.isShortcutInstalled != installed {
                    bridge.isShortcutInstalled = installed
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    @ViewBuilder
    private var testStatusChip: some View {
        switch bridge.livePhase {
        case .listening:
            Chip(text: L("handsfree.test.listeningBadge"), ok: true)
        case .processing:
            Chip(text: L("handsfree.test.processingBadge"), ok: false)
        case .succeeded:
            Chip(text: L("handsfree.test.passedBadge"), ok: true)
        case .failed:
            Chip(text: L("handsfree.test.failedBadge"), ok: false)
        case .idle:
            if bridge.lastTriggeredAt != nil {
                Chip(text: L("handsfree.test.received"), ok: true)
            } else {
                Chip(text: L("handsfree.test.waiting"), ok: false)
            }
        }
    }

    private var testBoxBorderColor: Color {
        switch bridge.livePhase {
        case .listening, .succeeded: return Theme.state(scheme)
        case .failed: return .red
        default: return Theme.rule(scheme)
        }
    }

    private func troubleshootItem(_ q: String, _ a: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: q).font(Theme.text(12.5, medium: true))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: a).font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct HandsFreeStepHeader: View {
    let number: String
    let title: String
    let bodyText: String
    let done: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Theme.state(scheme)))
                } else {
                    Text(verbatim: number)
                        .font(Theme.label(11))
                        .foregroundStyle(Theme.onStructure(scheme))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Theme.structure(scheme)))
                }
            }
            .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(Theme.text(13.5, medium: true))
                Text(verbatim: bodyText)
                    .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Loads the bundled 2x Retina KO/EN screenshot for each Vocal Shortcuts setup step.
private struct HandsFreeGuideImage: View {
    let step: Int
    @Environment(\.colorScheme) private var scheme

    private var image: NSImage? {
        let suffix = UILanguage.isKorean ? "ko" : "en"
        let name = "hf-step\(step)-\(suffix)"
        if let url = Bundle.main.url(forResource: name, withExtension: "png") ??
            Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "HandsFreeGuide") {
            return NSImage(contentsOf: url)
        }
        return nil
    }

    var body: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 468)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.rule(scheme), lineWidth: 1))
        }
    }
}

/// Optional onboarding card on `DoneStep` (shown ONLY on macOS 15+ Apple Silicon, labeled Advanced · Optional).
struct HandsFreeOnboardingCard: View {
    var onOpenSetup: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.state(scheme))
                    .frame(width: 34, height: 34)
                    .background(Theme.well(scheme), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: L("handsfree.onboarding.title")).font(Theme.display(15))
                        ModeBadge(kind: .advancedOptional)
                    }
                    Text(verbatim: L("handsfree.onboarding.body"))
                        .font(Theme.text(12)).foregroundStyle(Theme.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(L("handsfree.onboarding.button"), action: onOpenSetup)
                    .buttonStyle(GhostButton())
            }
        }
    }
}
