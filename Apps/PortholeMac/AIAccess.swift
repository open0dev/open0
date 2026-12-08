// SPDX-License-Identifier: Apache-2.0
// AI apps on this Mac (docs/AI-CONNECTOR.md): the consent prompt, the bar that shows one is connected,
// the ⌃⌥⌘. hotkey that stops it, and Settings › AI. Open0's own windows can't be clicked or seen by an AI app.

import AppKit
import Carbon.HIToolbox
import PortholeCore
import PortholeHostKit
import SwiftUI
import UniformTypeIdentifiers

extension AIScope {
    var ask: String {
        switch self {
        case .see: return String(localized: "see this Mac's screen")
        case .control: return String(localized: "use this Mac's mouse and keyboard")
        case .clipboard: return String(localized: "read and write this Mac's clipboard")
        }
    }
}

extension AIStatus {
    var activity: String {
        if paused { return String(localized: "Waiting: a device is connected") }
        return controlling ? String(localized: "Controlling this Mac") : String(localized: "Seeing the screen")
    }
    var elapsed: String {
        let s = max(0, Int(Date().timeIntervalSince(startedAt)))
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
    /// Changes when the bar should redraw.
    var barKey: String { "\(id)-\(controlling)-\(paused)" }
}

// MARK: - The bar

struct AIInUseBar: View {
    let status: AIStatus
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.peer.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text("\(status.activity) · \(status.elapsed) · ⌃⌥⌘. stops")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
            }
            .frame(maxWidth: 300, alignment: .leading)
            Button("Stop", role: .destructive, action: stop)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .panelGlass(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.orange.opacity(0.7)))
        .fixedSize()
    }
}

// MARK: - Consent

struct AIConsentView: View {
    let request: AIRequest
    let answer: (AIConsent) -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var hero: CGFloat = 30

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles").font(.system(size: hero)).foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("\(request.peer.name) wants to \(request.scope.ask)")
                .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 6) {
                Text("It asked through Open0 from \(request.peer.detail).")
                if let says = request.says { Text("It says it is \(says).").foregroundStyle(.secondary) }
                Text(explanation).foregroundStyle(.secondary)
            }
            .font(.callout)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Don't Allow", role: .cancel) { answer(.deny) }.keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity)
                Button("Always Allow") { answer(.always) }
                    .frame(maxWidth: .infinity)
                Button("Allow Once") { answer(.once) }.keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 420)
    }

    private var explanation: String {
        switch request.scope {
        case .see:
            return String(localized: "It will get screenshots of this Mac, which its AI service receives. Password managers, blocked apps and Open0's own windows are left out.")
        case .control:
            return String(localized: "It will be able to click, type and press keys in other apps as you. Password fields, the lock screen, blocked apps and Open0 are off-limits. Move the mouse to take over; press ⌃⌥⌘. to stop it. An unused permission lapses after 30 minutes.")
        case .clipboard:
            return String(localized: "It will be able to read what you copy and replace it. Passwords copied from a password manager are never given out.")
        }
    }
}

@MainActor
final class AIConsentController {
    private var panel: NSPanel?
    private var shown: UUID?

    func show(_ request: AIRequest?, answer: @escaping (AIRequest, AIConsent) -> Void) {
        guard request?.id != shown else { return }
        panel?.orderOut(nil)
        panel = nil
        shown = request?.id
        guard let request else { return }
        let hosting = NSHostingView(rootView: AIConsentView(request: request) { answer(request, $0) }.themed())
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.contentView = hosting
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.center()
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        panel = p
    }
}

// MARK: - Questions (`ask_person`)

struct AIQuestionView: View {
    let question: AIQuestion
    let answer: (Bool?) -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var hero: CGFloat = 30

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "questionmark.bubble").font(.system(size: hero)).foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(question.byOpen0 ? "Open0 checks first" : "\(question.peer.name) asks").font(.headline)
            Text(verbatim: question.text)
                .font(.body).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(10).frame(maxWidth: .infinity)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            Text(question.byOpen0
                 ? "\(question.peer.name) is about to press a button that may send, buy or delete something. No answer counts as No."
                 : "These are the app's own words. Answer only if you know what it's about; no answer counts as No.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(question.byOpen0 ? "Don't Press" : "No", role: .cancel) { answer(false) }.keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity)
                Button(question.byOpen0 ? "Press" : "Yes") { answer(true) }
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 380)
    }
}

@MainActor
final class AIQuestionController {
    private var panel: NSPanel?
    private var shown: UUID?

    /// Nil hides it, as when a device the person chose answered first.
    func show(_ question: AIQuestion?, answer: @escaping (AIQuestion, Bool?) -> Void) {
        guard question?.id != shown else { return }
        panel?.orderOut(nil)
        panel = nil
        shown = question?.id
        guard let question else { return }
        let hosting = NSHostingView(rootView: AIQuestionView(question: question) { answer(question, $0) }.themed())
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.contentView = hosting
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.center()
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        panel = p
    }
}

// MARK: - ⌃⌥⌘. stops the AI app

/// A global hotkey through Carbon's RegisterEventHotKey, which needs no extra permission.
@MainActor
final class AIHotKey {
    var action: () -> Void = {}
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func set(_ on: Bool) { on ? register() : unregister() }

    private func register() {
        guard ref == nil else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
                guard let userData else { return noErr }
                let me = Unmanaged<AIHotKey>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in me.action() }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        RegisterEventHotKey(UInt32(kVK_ANSI_Period), UInt32(cmdKey | optionKey | controlKey),
                            EventHotKeyID(signature: OSType(0x4F30_4149), id: 1), GetApplicationEventTarget(), 0, &ref)
    }

    private func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

// MARK: - Settings › AI

struct AISettingsView: View {
    @EnvironmentObject var model: HostModel
    @State private var copied = false
    @State private var words = ""

    private var ai: AISettings { model.settings.ai }
    private var command: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/open0-host").path + " mcp" }

    var body: some View {
        Form {
            Section {
                Toggle("Let AI apps on this Mac use Open0", isOn: Binding(get: { ai.enabled }, set: { model.setAI(\.enabled, $0) }))
                Text("Apps such as Claude Code connect through a local connection on this Mac only; nothing is opened to the network. Each app asks you here first. On its own this lets them see the screen.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Also let them use the mouse and keyboard", isOn: Binding(get: { ai.allowControl }, set: { model.setAI(\.allowControl, $0) }))
                    .disabled(!ai.enabled)
                Toggle("Also let them read and write the clipboard", isOn: Binding(get: { ai.allowClipboard }, set: { model.setAI(\.allowClipboard, $0) }))
                    .disabled(!ai.enabled)
                Toggle("Ask before pressing Send, Buy, Delete and the like", isOn: Binding(get: { ai.confirmButtons }, set: { model.setConfirmButtons($0) }))
                    .disabled(!ai.enabled || !ai.allowControl)
                if ai.confirmButtons {
                    TextField("Buttons to ask about", text: $words, prompt: Text(AISettings.defaultSensitiveWords.joined(separator: ", ")))
                        .onAppear { words = ai.sensitiveWords.joined(separator: ", ") }
                        .onSubmit { model.setSensitiveWords(words) }
                        .disabled(!ai.enabled || !ai.allowControl)
                }
                Text("Open0 asks you here, and on the devices with a bell in Settings › Devices, before an AI app presses or clicks a button with one of these words. Separate them with commas.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("A bar shows while an app is connected; Stop or ⌃⌥⌘. ends it. Moving the mouse pauses it, and a connected device always comes first. Password fields, the lock screen, blocked apps and Open0's own windows are always off-limits. Everything it does is in the connection log.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Connect an app") {
                Text(command)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Button(copied ? String(localized: "Copied") : String(localized: "Copy Command")) {
                        model.copy(command); copied = true
                    }
                    Button("Copy for Claude Code") { model.copy("claude mcp add open0 -- \(command)") }
                }
                Text("AI apps start this command to reach Open0. Claude Code can also install the Open0 plugin.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let apps = model.snapshot?.aiApps, !apps.isEmpty {
                Section("Always allowed") {
                    ForEach(apps) { app in
                        LabeledContent {
                            Button("Remove") { model.forgetAIApp(app.id) }.controlSize(.small)
                        } label: {
                            Text(app.name)
                            Text(app.scopes.sorted { $0.rawValue < $1.rawValue }.map(\.ask).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Blocked apps") {
                ForEach(ai.blockedApps, id: \.self) { id in
                    LabeledContent(Self.name(of: id)) {
                        Button("Remove") { model.update { $0.ai.blockedApps.removeAll { $0 == id } } }.controlSize(.small)
                    }
                }
                Button("Add App…", action: addBlocked)
                Text("Left out of screenshots and never clicked or typed into. Password managers are here to start with.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private static func name(of bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path)
    }

    private func addBlocked() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
              !ai.blockedApps.contains(id) else { return }
        model.update { $0.ai.blockedApps.append(id) }
    }
}
