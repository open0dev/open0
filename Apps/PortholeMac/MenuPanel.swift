// SPDX-License-Identifier: Apache-2.0
// The panel that drops down from the menu bar icon.

import PortholeCore
import PortholeHostKit
import SwiftUI

struct MenuPanel: View {
    @EnvironmentObject var model: HostModel
    @EnvironmentObject var clipboard: ClipboardHistory
    @EnvironmentObject var hosts: HostsModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var showHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !model.permissionsOK { permissionsCard }
            if let error = model.startError { errorCard(error) }

            sessionCard
            aiCard
            actions
            if !quickHosts.isEmpty { quickConnectCard }
            if model.snapshot?.tailcatActive == true || !(model.snapshot?.devices ?? []).isEmpty { devicesCard }

            footer
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            hosts.learnOwn(id: model.server?.hostID, snapshot: model.snapshot)
            if !quickHosts.isEmpty { hosts.refreshStatus() }
        }
        .onReceive(model.$snapshot) { hosts.learnOwn(id: model.server?.hostID, snapshot: $0) }
    }

    private func open(_ id: String) {
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showSettings(_ pane: SettingsPane? = nil) {
        if let pane { UserDefaults.standard.set(pane.rawValue, forKey: SettingsPane.key) }
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Actions

    private var actions: some View {
        HStack(spacing: 8) {
            ActionTile(title: "Add Device", symbol: "qrcode") { open("pairing") }
                .disabled(!model.isRunning)
                .help("Pair an iPhone, iPad or Mac with this Mac")
            ActionTile(title: "Control a Computer", symbol: "desktopcomputer") { open("macs") }
                .help("Control another computer")
            ActionTile(title: "Help Someone", symbol: "person.2.wave.2") { open("help") }
                .help("Help someone with their iPhone or iPad")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            AppGlyph()
            VStack(alignment: .leading, spacing: 2) {
                Text("Open0").font(.headline)
                HStack(spacing: 6) {
                    StatusDot(color: statusColor, pulsing: model.snapshot?.session != nil, symbol: statusSymbol)
                    Text(statusLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if model.snapshot?.session != nil || model.snapshot?.ai != nil {
                Text("In use").font(.caption.weight(.semibold)).foregroundStyle(.green)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.green.opacity(0.15), in: Capsule())
            }
        }
    }

    /// "Studio · Ready on Tailscale and Tailcat"
    private var statusLine: String {
        let name = model.snapshot?.hostName ?? ""
        return name.isEmpty ? statusText : "\(name) · \(statusText)"
    }

    private var statusColor: Color {
        if model.startError != nil || !model.permissionsOK { return .orange }
        if model.snapshot?.session != nil { return .green }
        return model.isRunning ? .accentColor : .secondary
    }

    private var statusSymbol: String {
        if model.startError != nil || !model.permissionsOK { return "exclamationmark.triangle.fill" }
        if model.snapshot?.session != nil { return "dot.radiowaves.left.and.right" }
        return model.isRunning ? "checkmark.circle.fill" : "pause.circle"
    }

    private var statusText: String {
        if !model.permissionsOK { return String(localized: "Needs permission") }
        if model.startError != nil { return String(localized: "Needs attention") }
        if model.snapshot?.session != nil { return String(localized: "In use") }
        if model.busy { return String(localized: "Starting…") }
        guard model.isRunning else { return String(localized: "Stopped") }
        switch (model.snapshot?.tailscaleActive == true, model.snapshot?.tailcatActive == true) {
        case (true, true): return String(localized: "Ready on Tailscale and Direct")
        case (true, false): return String(localized: "Ready on Tailscale")
        case (false, true): return String(localized: "Ready on Direct")
        case (false, false): return String(localized: "Ready")
        }
    }

    // MARK: Permissions / errors

    private var permissionsCard: some View {
        Card {
            Label("Open0 needs two permissions", systemImage: "lock.shield").font(.subheadline.weight(.semibold))
            permissionRow(String(localized: "Screen Recording"), String(localized: "to show your screen"), ok: model.screenRecordingOK) { model.requestScreenRecording() }
            permissionRow(controlPermissionName, String(localized: "to control mouse and keyboard"), ok: model.accessibilityOK) { model.requestAccessibility() }
        }
    }

    /// Recent macOS versions show the Accessibility permission as "Device Control and Data Access".
    private var controlPermissionName: String {
        if #available(macOS 27, *) { return String(localized: "Device Control and Data Access") }
        return String(localized: "Accessibility")
    }

    private func permissionRow(_ title: String, _ why: String, ok: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
                .accessibilityLabel(ok ? "Allowed" : "Not allowed yet")
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.callout)
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button("Allow…", action: action).controlSize(.small) }
        }
    }

    private func errorCard(_ message: String) -> some View {
        Card {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Button("Try Again") { Task { await model.restart() } }.controlSize(.small)
        }
    }

    // MARK: Session

    @ViewBuilder
    private var sessionCard: some View {
        if let s = model.snapshot?.session {
            Card {
                HStack(spacing: 10) {
                    Image(systemName: s.device?.symbol ?? s.symbol)
                        .font(.title2).foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.peerName).font(.callout.weight(.semibold)).lineLimit(1)
                        if let what = s.device?.summary { Text(verbatim: what).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text("\(s.activity) · \(s.viaName) · \(s.elapsed)")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    Spacer()
                    Button("Disconnect", role: .destructive) { model.disconnect() }
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: AI app

    @ViewBuilder
    private var aiCard: some View {
        if let s = model.snapshot?.ai {
            Card {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").font(.title2).foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.peer.name).font(.callout.weight(.semibold)).lineLimit(1)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text("\(s.activity) · \(s.elapsed)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    Spacer()
                    Button("Stop", role: .destructive) { model.stopAI() }.controlSize(.small)
                }
            }
        }
    }

    // MARK: Quick connect

    /// Computers this Mac can control, last used first: one click shows the screen.
    private var quickHosts: [PairedHost] {
        hosts.hosts
            .filter { $0.oneTime != true && !$0.needsPairing && !hosts.isThisMac($0) }
            .sorted { ($0.lastConnected ?? .distantPast, $1.name) > ($1.lastConnected ?? .distantPast, $0.name) }
    }

    private var quickConnectCard: some View {
        Card {
            HStack {
                Text("Quick Connect").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { open("macs") } label: {
                    HStack(spacing: 2) { Text("All Computers"); Image(systemName: "chevron.right").imageScale(.small) }
                }
                .buttonStyle(.borderless).font(.caption)
            }
            VStack(spacing: 2) {
                ForEach(quickHosts.prefix(4)) { host in
                    QuickConnectRow(host: host, status: hosts.status[host.id]) { connect(host, $0) }
                }
            }
        }
    }

    private func connect(_ host: PairedHost, _ kind: SessionKind) {
        openWindow(id: "session", value: OpenRequest(hostID: host.id, kind: kind))
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Devices

    private var devicesCard: some View {
        Card {
            HStack {
                Text("Devices").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { showSettings(.devices) } label: {
                    HStack(spacing: 2) { Text("All Devices"); Image(systemName: "chevron.right").imageScale(.small) }
                }
                .buttonStyle(.borderless).font(.caption)
            }
            let session = model.snapshot?.session?.deviceID
            let devices = (model.snapshot?.devices ?? []).sorted {
                ($0.id == session ? 1 : 0, $0.lastActivity) > ($1.id == session ? 1 : 0, $1.lastActivity)
            }
            if devices.isEmpty {
                Text("No devices yet.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(devices.prefix(3)) { d in
                DeviceRow(device: d, days: model.settings.autoRevokeDays, inUse: session == d.id)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if let snap = model.snapshot {
                Button { showSettings(.connections) } label: {
                    HStack(spacing: 10) {
                        WayIn(title: "Tailscale", on: snap.tailscaleActive)
                        WayIn(title: ConnectionMode.tailcat.label, on: snap.tailcatActive)
                    }
                }
                .buttonStyle(.plain)
                .help(snap.tailscale.running ? String(localized: "Ways in. Change them in Settings › Connections.")
                                             : String(localized: "Tip: with Tailscale on this Mac, your devices connect with no pairing at all."))
            }
            Spacer()
            if clipboard.enabled {
                Button { showHistory = true } label: { Image(systemName: "list.clipboard") }
                    .help("Clipboard History").accessibilityLabel("Clipboard History")
                    .popover(isPresented: $showHistory, arrowEdge: .bottom) {
                        ClipboardHistoryList(history: clipboard) { clipboard.copyLocal($0) }
                    }
            }
            Button { showSettings() } label: { Image(systemName: "gearshape") }
                .help("Settings").accessibilityLabel("Settings")
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .help("Quit Open0").accessibilityLabel("Quit Open0")
        }
        .buttonStyle(.borderless)
        .controlSize(.regular)
    }
}

/// One of the three big buttons in the panel.
private struct ActionTile: View {
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3).foregroundStyle(Color.accentColor)
                Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(hovering && enabled ? 0.9 : 0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovering = $0 }
    }
}

/// A saved computer in the panel: click the row for its screen, or the terminal button for a terminal.
private struct QuickConnectRow: View {
    let host: PairedHost
    let status: MacStatus?
    let connect: (SessionKind) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button { connect(.screen) } label: {
                HStack(spacing: 10) {
                    Image(systemName: host.symbol).frame(width: 20).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(host.name).font(.callout).lineLimit(1)
                        HStack(spacing: 5) {
                            StatusLight(status: status)
                            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "rectangle.on.rectangle").foregroundStyle(.secondary).opacity(hovering ? 1 : 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show the screen of \(host.name)")
            .accessibilityLabel(Text("Show the screen of \(host.name)"))
            .accessibilityValue(Text(verbatim: detail))
            if host.noTerminal != true {
                Button { connect(.terminal) } label: { Image(systemName: "terminal") }
                    .buttonStyle(.borderless)
                    .help("Open a terminal on \(host.name)")
                    .accessibilityLabel(Text("Open a terminal on \(host.name)"))
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(.quaternary.opacity(hovering ? 0.8 : 0), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
    }

    /// "Ready · used 2 hours ago", or why it can't be used.
    private var detail: String {
        let s = status ?? .checking
        guard s == .ready, let last = host.lastConnected else { return s.label }
        return "\(s.label) · \(String(localized: "Used \(relative(last))"))"
    }
}

/// A way in, as status only: "● Tailscale".
private struct WayIn: View {
    let title: String
    let on: Bool
    var body: some View {
        HStack(spacing: 5) {
            StatusDot(color: on ? .green : Color.secondary.opacity(0.4), symbol: on ? "checkmark.circle.fill" : "minus.circle")
            Text(verbatim: title).font(.caption).foregroundStyle(on ? .primary : .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(on ? Text("On") : Text("Off"))
    }
}

/// A recent device in the panel. Terminal access and removal live in Settings › Devices.
struct DeviceRow: View {
    let device: PairedDevice
    let days: Int
    let inUse: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.symbol).frame(width: 20).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(device.name).font(.callout).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(expiringSoon ? .orange : .secondary).lineLimit(1)
            }
            Spacer()
            if inUse {
                Text("In use").font(.caption2.weight(.semibold)).foregroundStyle(.green)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var expiry: Date? { device.expiry(autoRevokeDays: days) }

    private var expiringSoon: Bool {
        guard let expiry, !inUse else { return false }
        return expiry.timeIntervalSinceNow < 3 * 86_400
    }

    private var detail: String {
        if expiringSoon, let expiry { return String(localized: "Expires \(relative(expiry))") }
        let used = inUse ? String(localized: "Now") : String(localized: "Used \(relative(device.lastActivity))")
        if device.terminalAllowed == true && TerminalShell.available { return String(localized: "\(used) · Terminal allowed") }
        return used
    }
}
