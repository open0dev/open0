// SPDX-License-Identifier: Apache-2.0
// This Mac as the controller: the list of Macs, and one window per session.

import AVFoundation
import PortholeCore
import PortholeHostKit
import SwiftUI

struct OpenRequest: Codable, Hashable {
    let hostID: String
    let kind: SessionKind
}

/// A menu bar app has no Dock icon or app switcher entry; its client windows need both.
@MainActor
enum ClientWindows {
    private static var open = 0
    static func appeared() {
        open += 1
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    static func disappeared() {
        open = max(0, open - 1)
        if open == 0 { NSApp.setActivationPolicy(.accessory) }
    }
}

// MARK: - Macs

struct MacsView: View {
    @EnvironmentObject var hosts: HostsModel
    @Environment(\.openWindow) private var openWindow
    @State private var adding = false
    @State private var removing: PairedHost?
    @State private var renaming: PairedHost?
    @State private var newName = ""
    @State private var savingPassword: PairedHost?
    @State private var historyFor: PairedHost?

    var body: some View {
        Group {
            if hosts.hosts.isEmpty {
                VStack(spacing: 12) {
                    AppGlyph(size: 72)
                    Text("Control your other computers").font(.title3.weight(.semibold))
                    Text("Install Open0 on the other computer, then add it here.").foregroundStyle(.secondary)
                    Button("Add a Computer…") { adding = true }.buttonStyle(.borderedProminent).controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(hosts.hosts) { host in row(host) }
            }
        }
        .frame(minWidth: 520, minHeight: 320)
        .toolbar {
            Button { openWindow(id: "help") } label: { Label("Help Someone", systemImage: "person.2.wave.2") }
                .help("Help someone with their iPhone or iPad")
            Button { adding = true } label: { Label("Add a Computer", systemImage: "plus") }
        }
        .sheet(isPresented: $adding) { AddMacSheet() }
        .sheet(item: $savingPassword) { SavePasswordSheet(host: $0) }
        .sheet(item: $historyFor) { host in
            VStack(alignment: .leading, spacing: 12) {
                Text("\(host.name) History").font(.headline)
                List { ConnectionHistoryList(entries: ConnectionHistory.entries(for: host.id)) }.frame(minHeight: 240)
                Text("Sessions from this Mac, newest first. Kept only here.").font(.caption).foregroundStyle(.secondary)
                HStack { Spacer(); Button("Done") { historyFor = nil }.keyboardShortcut(.defaultAction) }
            }
            .padding(20).frame(width: 440)
        }
        .confirmationDialog("Forget \(removing?.name ?? "this Mac")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(hosts.syncOn ? String(localized: "Forget on All Devices") : String(localized: "Forget"), role: .destructive) { if let r = removing { hosts.remove(r) }; removing = nil }
        }
        .alert("Rename this computer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { host in
            TextField(host.macName ?? host.name, text: $newName)
            Button("Rename") { hosts.rename(host, to: newName) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Only changes the name in your list. Leave it empty to use the computer's own name.") }
        .onAppear { ClientWindows.appeared(); hosts.refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in hosts.refreshStatus() }
        .onDisappear { ClientWindows.disappeared() }
    }

    /// Why the light is grey or red, if it is.
    private func problem(_ host: PairedHost) -> String? {
        switch hosts.status[host.id] {
        case .off(let why)?, .noAccess(let why)?: return why
        default: return nil
        }
    }

    private func row(_ host: PairedHost) -> some View {
        let own = hosts.isThisMac(host)
        return HStack(spacing: 12) {
            Image(systemName: own ? DeviceInfo.current.symbol : host.symbol).font(.title2).foregroundStyle(own ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint)).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(host.name).font(.headline).lineLimit(1).foregroundStyle(own ? .secondary : .primary)
                    if own {
                        Text("This Mac").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2).background(.quaternary, in: Capsule())
                    }
                }
                HStack(spacing: 6) {
                    if !own { StatusLight(status: hosts.status[host.id]) }
                    Text(own ? (host.device ?? .current).summary ?? "" : host.needsPairing ? String(localized: "Synced from iCloud. Pair this Mac with it to connect.")
                         : [problem(host), host.device?.summary, host.usesTailscale ? "Tailscale" : nil, host.usesTailcat ? ConnectionMode.tailcat.label : nil,
                          host.lastConnected.map { "used \(relative($0))" }].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if own {
                Button("Screen") {}.disabled(true).help("A Mac can't control itself.")
            } else if host.needsPairing {
                Button("Pair…") { adding = true }
            } else {
                Button("Screen") { openWindow(id: "session", value: OpenRequest(hostID: host.id, kind: .screen)) }
                    .buttonStyle(.borderedProminent)
            }
            if host.noTerminal != true, !host.needsPairing, !own {
                Button("Terminal") { openWindow(id: "session", value: OpenRequest(hostID: host.id, kind: .terminal)) }
            }
            Menu {
                if !own, host.usesTailscale && host.usesTailcat {
                    Picker("Connect using", selection: Binding(get: { host.preferredRoute }, set: { hosts.setPreferredRoute($0, for: host) })) {
                        Text("Automatic").tag(ConnectionMode?.none)
                        Text("Tailscale").tag(ConnectionMode?.some(.tailscale))
                        Text(ConnectionMode.tailcat.label).tag(ConnectionMode?.some(.tailcat))
                    }
                }
                if !own { UnlockMenuItems(host: host) { savingPassword = host } }
                if !own { Button("History…") { historyFor = host } }
                Button("Rename…") { newName = host.name; renaming = host }
                if !own || !hosts.syncOn { Button("Forget This Computer…", role: .destructive) { removing = host } }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Options for \(host.name)")
        }
        .padding(.vertical, 6)
    }
}

struct AddMacSheet: View {
    @EnvironmentObject var hosts: HostsModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var status: String?
    @State private var busy = false
    @StateObject private var finder = MacFinder()
    /// Starts with the Linux steps showing, for `SampleScreens`.
    private let showLinux: Bool

    init(showLinux: Bool = false) { self.showLinux = showLinux }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Computer").font(.title2.weight(.semibold))
            if finder.searching || finder.canSearch {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("On your tailnet").font(.headline)
                        Spacer()
                        if finder.searching { ProgressView().controlSize(.small) } else {
                            Button("Search Again") { search() }.controlSize(.small)
                        }
                    }
                    ForEach(finder.found) { mac in
                        HStack {
                            Label(mac.name, systemImage: mac.symbol).lineLimit(1)
                            Spacer()
                            Button("Add") { text = mac.endpoint; add() }.disabled(busy).accessibilityLabel("Add \(mac.name)")
                        }
                    }
                    if !finder.searching, finder.found.isEmpty {
                        Text("No other computers with Open0 found.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            TextField("Name, Tailscale IP or Open0 link", text: $text)
                .textFieldStyle(.roundedBorder).onSubmit(add)
            Text("On your tailnet: type the other computer's name. Otherwise, choose Add a Device on that computer, then Copy Link, and paste it here.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LinuxSetup(expanded: showLinux).font(.callout)
            if let status { Text(status).foregroundStyle(busy ? Color.secondary : .orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add", action: add).keyboardShortcut(.defaultAction)
                    .disabled(busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear(perform: search)
    }

    private func search() {
        Task { await finder.search(hosts) { await TailscaleDetector.myMacs() } }
    }

    private func add() {
        let entry = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !entry.isEmpty else { return }
        let invite = PairingInvite(string: entry)
        if invite == nil, entry.contains("://") { status = String(localized: "That isn't an Open0 link."); return }
        busy = true
        status = String(localized: "Connecting…")
        Task {
            do {
                if let invite { _ = try await hosts.add(invite) { status = String(localized: "Allow it on the other computer if it shows this code: \($0)") } } else { _ = try await hosts.addTailnetMac(name: entry) }
                dismiss()
            } catch {
                busy = false
                status = SessionModel.describe(error)
            }
        }
    }
}

// MARK: - Session window

struct ClientSessionView: View {
    @StateObject var model: SessionModel
    @EnvironmentObject private var clipboard: ClipboardHistory
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(TrackpadLayout.key) private var showTrackpad = false
    /// In full screen, keep the toolbar showing instead of hiding it with the menu bar.
    @AppStorage("pinSessionToolbar") private var pinToolbar = false

    var body: some View {
        ZStack {
            Color.black
            switch model.kind {
            case .screen:
                RemoteScreen(model: model)
                    .dropDestination(for: URL.self) { urls, _ in
                        let files = urls.filter(\.isFileURL)
                        guard model.state == .connected, model.extras.hasClipboard, !files.isEmpty else { return false }
                        model.extras.send(files)
                        return true
                    }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { model.extras.area = $0 }
            case .terminal: TerminalScreen(model: model).padding(6).opacity(model.state == .connected ? 1 : 0.35)
            case .approve: EmptyView()      // never opened as a window
            }
            if model.kind == .screen, showTrackpad, model.state == .connected { trackpad }
            overlay
            VStack {
                UnlockBanner(model: model); QualitySuggestion(model: model); ExtrasBanner(extras: model.extras)
                if let call = model.call { CallBanner(call: call) }
                Spacer()
            }.padding(.top, 10)
        }
        .animation(reduceMotion ? nil : .snappy, value: model.suggestion)
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle("\(model.host.name) \(model.kind == .screen ? "Screen" : "Terminal")")
        .navigationSubtitle(model.state == .connected ? model.summary : "")
        .toolbar {
            if model.canChangeQuality {
                Menu { QualityMenuItems(model: model) } label: { Label("Quality", systemImage: "gauge.with.dots.needle.50percent") }
                    .help("Picture quality")
            }
            if model.kind == .screen {
                if clipboard.enabled, model.extras.hasClipboard {
                    HistoryToolbarButton(history: clipboard, extras: model.extras)
                }
                MacExtras(extras: model.extras)
                Toggle(isOn: $showTrackpad) { Label("Trackpad", systemImage: "computermouse") }
                    .help("Show an on-screen trackpad")
                // Control-Up and Control-Down here would open this Mac's Mission Control. Only the other computer's own.
                ForEach(SystemShortcut.available(on: model.platform), id: \.self) { shortcut in
                    Button { model.send(shortcut) } label: { Label(shortcut.title, systemImage: shortcut.symbol) }
                        .help(shortcut.help(on: model.host.name))
                        .disabled(model.state != .connected)
                }
            }
            if let call = model.call, model.state == .connected { CallToolbarButton(call: call) }
            if #available(macOS 15, *) {
                Toggle(isOn: $pinToolbar) { Label(pinToolbar ? "Unpin Toolbar" : "Pin Toolbar", systemImage: pinToolbar ? "pin.fill" : "pin") }
                    .help("Keep the toolbar showing in full screen")
            }
            Button { model.stop(); dismissWindow() } label: { Label("Disconnect", systemImage: "xmark.circle") }
                .help("Disconnect from \(model.host.name)")
        }
        .modifier(PinnedToolbar(pinned: pinToolbar))
        .preferredColorScheme(.dark)
        .onAppear { ClientWindows.appeared(); model.extras.history = clipboard; model.start() }
        .onDisappear { model.stop(); ClientWindows.disappeared() }
    }

    private var trackpad: some View {
        GeometryReader { g in
            let panel = TrackpadLayout.panel(in: g.size)
            MacTrackpad { model.send($0) }
                .frame(width: panel.width, height: panel.height)
                .position(x: panel.midX, y: panel.midY)
        }
    }

    @ViewBuilder
    private var overlay: some View {
        switch model.state {
        case .connected: EmptyView()
        case .connecting:
            ProgressView(model.waitingForApproval ? "Waiting for \(model.host.name) to allow this Mac…"
                          : model.reconnecting ? "Reconnecting to \(model.host.name)…" : "Connecting to \(model.host.name)…").foregroundStyle(.white)
        case .ended(let reason):
            VStack(spacing: 12) {
                Text(reason).multilineTextAlignment(.center).frame(maxWidth: 360)
                HStack {
                    if model.canRetry { Button("Reconnect") { model.start() }.buttonStyle(.borderedProminent) }
                    Button("Close") { dismissWindow() }
                }
            }
            .padding(20)
            .panelGlass(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

/// A pinned toolbar stays in full screen; otherwise it hides with the menu bar, as before.
private struct PinnedToolbar: ViewModifier {
    let pinned: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.windowToolbarFullScreenVisibility(pinned ? .visible : .automatic)
        } else {
            content
        }
    }
}

/// The clipboard history dropdown, in the session's toolbar. Choosing an item copies it to both Macs.
private struct HistoryToolbarButton: View {
    @ObservedObject var history: ClipboardHistory
    let extras: SessionExtras
    @State private var open = false

    var body: some View {
        Button { open = true } label: { Label("Clipboard History", systemImage: "list.clipboard") }
            .help("Recently copied items — choose one to copy here and on the computer")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                ClipboardHistoryList(history: history, toBoth: true) { content in
                    history.copyLocal(content)
                    extras.pushClipboard(content)
                }
            }
    }
}

/// Clipboard, files, sound and displays, in the session's toolbar.
private struct MacExtras: View {
    @ObservedObject var extras: SessionExtras
    @State private var choosing = false
    @AppStorage(SessionExtras.shareKey) private var share = true

    var body: some View {
        if extras.displays.count > 1 || extras.canFit {
            Menu {
                if extras.displays.count > 1 {
                    Picker("Display", selection: Binding(get: { extras.display ?? 0 }, set: { extras.choose($0) })) {
                        ForEach(extras.displays, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.inline)
                }
                if extras.canFit {
                    Toggle("Fit to this window", isOn: Binding(get: { extras.fitted }, set: { extras.setFitted($0) }))
                }
            } label: { Label("Display", systemImage: "display.2") }
                .help("Choose a display, or fit the computer to this window")
        }
        if extras.hasAudio {
            Toggle(isOn: Binding(get: { extras.soundOn }, set: { extras.setSound($0) })) {
                Label("Sound", systemImage: extras.soundOn ? "speaker.wave.2.fill" : "speaker.slash")
            }
            .help("Play the other computer's sound here")
        }
        if extras.hasClipboard {
            Menu {
                Button("Copy from the Other Computer") { extras.copyFromMac() }
                Button("Paste to the Other Computer") { extras.pasteToMac() }
                Divider()
                Toggle("Share the Clipboard", isOn: $share)
                Divider()
                Button("Send Files…") { choosing = true }
            } label: { Label("Clipboard and Files", systemImage: "doc.on.clipboard") }
                .help("Copy, paste and send files. You can also drop files on the picture.")
                .fileImporter(isPresented: $choosing, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                    if case .success(let urls) = $0 { extras.send(urls) }
                }
        }
    }
}

struct RemoteScreen: NSViewRepresentable {
    let model: SessionModel
    func makeNSView(context: Context) -> RemoteScreenView {
        let view = RemoteScreenView(renderer: model.renderer)
        let m = model
        view.onEvent = { m.send($0) }
        view.onCopy = { m.extras.otherMayHaveCopied() }
        view.onLeave = { m.extras.otherMayHaveCopied(after: 0) }
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }
    func updateNSView(_ view: RemoteScreenView, context: Context) {}
}

/// The other Mac's picture. Pointer and keys go there while the window is in front.
final class RemoteScreenView: NSView {
    var onEvent: ((InputEvent) -> Void)?
    /// Command-C or Command-X went to the other computer.
    var onCopy: (() -> Void)?
    /// The window stopped being the one in front.
    var onLeave: (() -> Void)?
    private let renderer: VideoRenderer
    /// Modifier keys (Mac key codes) this view told the other computer are down.
    private var held: Set<UInt16> = []
    private var observer: NSObjectProtocol?

    init(renderer: VideoRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(renderer.layer)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.layer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = window.map {
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: $0, queue: .main) { [weak self] _ in
                self?.held.removeAll()
                self?.onEvent?(.releaseAll)
                self?.onLeave?()
            }
        }
    }

    override func resignFirstResponder() -> Bool {
        held.removeAll()
        onEvent?(.releaseAll)
        return true
    }

    private func move(_ e: NSEvent) {
        let size = renderer.videoSize
        let r = size.width > 0 && size.height > 0 ? AVMakeRect(aspectRatio: size, insideRect: bounds) : bounds
        guard r.width > 0, r.height > 0 else { return }
        let p = convert(e.locationInWindow, from: nil)
        onEvent?(.pointerMove(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1)))
    }
    private func press(_ b: MouseButton, _ down: Bool, _ e: NSEvent) {
        if down { window?.makeFirstResponder(self) }
        letGo(e)
        move(e)
        onEvent?(.button(b, down: down, clickCount: min(max(e.clickCount, 1), 3)))
    }

    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) { press(.left, true, e) }
    override func mouseUp(with e: NSEvent) { press(.left, false, e) }
    override func rightMouseDown(with e: NSEvent) { press(.right, true, e) }
    override func rightMouseUp(with e: NSEvent) { press(.right, false, e) }
    override func otherMouseDown(with e: NSEvent) { press(.middle, true, e) }
    override func otherMouseUp(with e: NSEvent) { press(.middle, false, e) }

    override func scrollWheel(with e: NSEvent) { letGo(e); onEvent?(Self.scrollEvent(e)) }

    static func scrollEvent(_ e: NSEvent) -> InputEvent {
        let scale = e.hasPreciseScrollingDeltas ? 1.0 : 10.0
        let phase: PortholeCore.ScrollPhase = e.momentumPhase.isEmpty
            ? (e.phase.contains(.began) ? .began : (e.phase.contains(.ended) || e.phase.contains(.cancelled) ? .ended : .changed))
            : .momentum
        return .scroll(dx: e.scrollingDeltaX * scale, dy: e.scrollingDeltaY * scale, phase: phase)
    }

    override func keyDown(with e: NSEvent) { letGo(e); key(e.keyCode, true) }
    override func keyUp(with e: NSEvent) { key(e.keyCode, false) }

    /// ⌘ shortcuts belong to the other Mac. macOS sends no keyUp for them.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, e.type == .keyDown, e.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: e)
        }
        letGo(e)
        key(e.keyCode, true)
        key(e.keyCode, false)
        if e.keyCode == 0x08 || e.keyCode == 0x07, !e.modifierFlags.contains(.control) { onCopy?() }   // C, X
        return true
    }

    /// A modifier this Mac no longer holds goes up on the other computer too. Its release can miss this view (a
    /// shortcut macOS takes for itself, a menu or another window in front for a moment); a Control that stayed down
    /// there turned every click into a right click until reconnecting.
    private func letGo(_ e: NSEvent) {
        guard !held.isEmpty else { return }
        let now = e.modifierFlags
        for (code, flag) in Self.modifiers where held.contains(code) && !now.contains(flag) { key(code, false) }
    }

    private static let modifiers: [(UInt16, NSEvent.ModifierFlags)] = [
        (0x3B, .control), (0x3E, .control), (0x38, .shift), (0x3C, .shift),
        (0x3A, .option), (0x3D, .option), (0x37, .command), (0x36, .command),
    ]

    override func flagsChanged(with e: NSEvent) {
        let mask: UInt
        switch e.keyCode {          // device-dependent bits, so left and right stay apart
        case 0x3B: mask = 0x0001
        case 0x38: mask = 0x0002
        case 0x3C: mask = 0x0004
        case 0x37: mask = 0x0008
        case 0x36: mask = 0x0010
        case 0x3A: mask = 0x0020
        case 0x3D: mask = 0x0040
        case 0x3E: mask = 0x2000
        default: return             // Caps Lock and Fn stay on this Mac
        }
        key(e.keyCode, e.modifierFlags.rawValue & mask != 0)
    }

    private func key(_ code: UInt16, _ down: Bool) {
        if Self.modifiers.contains(where: { $0.0 == code }) {
            if down { held.insert(code) } else { held.remove(code) }
        }
        if let usage = KeyMap.hidUsage(forMacKeyCode: code) { onEvent?(.key(hidUsage: usage, down: down)) }
    }
}
