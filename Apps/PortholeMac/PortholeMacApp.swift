// SPDX-License-Identifier: Apache-2.0
// Porthole for Mac: a menu bar app. No Dock icon (LSUIElement).

import PortholeCore
import PortholeHostKit
import SwiftUI

@main
struct PortholeMacApp: App {
    @StateObject private var model = HostModel.make()
    @StateObject private var hosts = HostsModel()
    @StateObject private var clipboard = ClipboardHistory()

    init() {
        #if DEBUG
        SampleScreens.renderIfAsked()
        #endif
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPanel()
                .environmentObject(model)
                .environmentObject(clipboard)
                .environmentObject(hosts)
                .themed()
        } label: {
            menuIcon
        }
        .menuBarExtraStyle(.window)

        Window("Add a Device", id: "pairing") {
            LockGate(reason: String(localized: "add a device")) { PairingView().environmentObject(model) }.themed()
                .onAppear { ClientWindows.appeared() }.onDisappear { ClientWindows.disappeared() }
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        Window("Computers", id: "macs") {
            LockGate(reason: String(localized: "show your computers")) { MacsView().environmentObject(hosts) }.themed()
                .onAppear { hosts.learnOwn(id: model.server?.hostID, snapshot: model.snapshot); hosts.sync() }
                .onReceive(model.$snapshot) { hosts.learnOwn(id: model.server?.hostID, snapshot: $0) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in hosts.sync() }
        }
        .defaultSize(width: 560, height: 380)

        Window("Help Someone", id: "help") { HelpSomeoneView().themed() }
            .defaultSize(width: 440, height: 420)

        WindowGroup(id: "session", for: OpenRequest.self) { $open in
            if let open, let host = hosts.hosts.first(where: { $0.id == open.hostID }), !hosts.isThisMac(host) {
                LockGate(reason: "connect", connectingTo: host.name) {
                    ClientSessionView(model: SessionModel(host: host, kind: open.kind, onConnected: { hosts.markConnected(host, device: $0, hostKey: $1, answeredAs: $2, via: $3) },
                                                          onHostsTerminal: { hosts.setHostsTerminal($0, for: host) },
                                                          onRemoved: { hosts.removedByMac(host) }))
                        .environmentObject(clipboard)
                }
                .onDisappear { hosts.sessionClosed(host) }
                .id(open)
                .themed()
            }
        }
        .defaultSize(width: 1100, height: 720)
        .commandsRemoved()

        Settings {
            LockGate(reason: String(localized: "change Open0's settings")) { SettingsView().environmentObject(model).environmentObject(hosts).environmentObject(clipboard) }.themed()
                .onAppear { ClientWindows.appeared() }.onDisappear { ClientWindows.disappeared() }
        }
    }

    private var menuIcon: Image {
        if model.snapshot?.session != nil || model.snapshot?.ai != nil { return Image("MenuActive") }
        if !model.permissionsOK || model.startError != nil { return Image(systemName: "exclamationmark.circle") }
        return Image("Menu")
    }
}

// MARK: - Shared bits

extension HostsModel {
    /// Tells the list which saved computer is this Mac, so it can't be picked.
    func learnOwn(id: String?, snapshot s: HostSnapshot?) {
        if let id, id != ownHostID { ownHostID = id }
        let ts = s?.tailscale
        let own = [s?.tailscaleEndpoint, ts?.dnsName, ts?.ipv4].compactMap { $0 }
        if own != ownEndpoints { ownEndpoints = own }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension View {
    /// Liquid Glass on macOS 26 and later, a material below. Both follow Reduce Transparency.
    @ViewBuilder
    func panelGlass<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}

/// A colored dot. With Differentiate Without Color it shows `symbol` instead, so the color isn't the only cue.
/// It pulses while in use, unless Reduce Motion is on.
struct StatusDot: View {
    var color: Color
    var pulsing = false
    var symbol = "circle.fill"
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.accessibilityDifferentiateWithoutColor) private var noColor
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        if noColor {
            Image(systemName: symbol).font(.caption.weight(.semibold)).foregroundStyle(color).accessibilityHidden(true)
        } else {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .overlay { if contrast == .increased { Circle().strokeBorder(.primary.opacity(0.6), lineWidth: 1) } }
                .overlay(Circle().stroke(color.opacity(0.5), lineWidth: 4).scaleEffect(on ? 1.8 : 1).opacity(pulsing && !still ? (on ? 0 : 1) : 0))
                .onAppear {
                    guard pulsing, !still else { return }
                    withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { on = true }
                }
                .accessibilityHidden(true)
        }
    }
}

struct AppGlyph: View {
    var size: CGFloat = 34
    var body: some View {
        Image("Logo")
            .resizable()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

extension PairedDevice {
    var symbol: String {
        if let info { return info.symbol }
        let n = name.lowercased()
        if n.contains("ipad") { return "ipad" }
        if n.contains("mac") { return "laptopcomputer" }
        return "iphone"
    }
}

func relative(_ date: Date) -> String {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .full
    return f.localizedString(for: date, relativeTo: Date())
}
