// SPDX-License-Identifier: Apache-2.0
// Settings: a sidebar of panes grouped by what people come to do.

import PortholeCore
import PortholeHostKit
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, connections, devices, permissions, screen, ai, security, notifications, otherMacs, updates, about
    var id: String { rawValue }

    /// The sidebar remembers this, and the menu can open a pane by setting it.
    static let key = "settings.pane"

    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .connections: "Connections"
        case .devices: "Devices"
        case .permissions: "Permissions"
        case .screen: "Screen Sharing"
        case .ai: "AI Apps"
        case .security: "Security & Privacy"
        case .notifications: "Notifications"
        case .otherMacs: "Other Computers"
        case .updates: "Updates"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .connections: "point.3.connected.trianglepath.dotted"
        case .devices: "laptopcomputer.and.iphone"
        case .permissions: "hand.raised.fill"
        case .screen: "display"
        case .ai: "sparkles"
        case .security: "lock.fill"
        case .notifications: "bell.badge.fill"
        case .otherMacs: "laptopcomputer"
        case .updates: "arrow.down.circle.fill"
        case .about: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .general, .about: .gray
        case .connections: .blue
        case .devices: Color(red: 0, green: 0.42, blue: 0.28)
        case .permissions: .orange
        case .screen: .indigo
        case .ai: Color(red: 0.85, green: 0.28, blue: 0.06)
        case .security: Color(white: 0.24)
        case .notifications: .red
        case .otherMacs: Color(red: 0.04, green: 0.52, blue: 1)
        case .updates: .teal
        }
    }

    /// Panes the App Store or a TestFlight build has no use for are left out.
    var shown: Bool {
        switch self {
        case .ai: !Sandbox.active
        case .updates: Updater.shared.source == .direct || Updater.shared.source == .built
        default: true
        }
    }

    static let groups: [(LocalizedStringKey, [SettingsPane])] = [
        ("This Mac", [.general, .connections, .devices, .permissions, .screen, .ai]),
        ("Privacy", [.security, .notifications]),
        ("Controlling Other Computers", [.otherMacs]),
        ("Open0", [.updates, .about]),
    ]
}

struct SettingsView: View {
    @AppStorage(SettingsPane.key) private var pane = SettingsPane.general

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { Optional(pane) }, set: { if let p = $0 { pane = p } })) {
                ForEach(SettingsPane.groups, id: \.1) { title, panes in
                    Section(title) {
                        ForEach(panes.filter(\.shown)) { p in
                            HStack(spacing: 8) {
                                SettingsTile(symbol: p.symbol, color: p.color)
                                Text(p.title)
                            }
                            .tag(p)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(210)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
                .navigationTitle(pane.title)
                .formStyle(.grouped)
        }
        .frame(width: 780, height: 560)
        .onAppear { if !pane.shown { pane = .general } }
    }

    @ViewBuilder private var detail: some View {
        switch pane {
        case .general: GeneralPane()
        case .connections: ConnectionsPane()
        case .devices: DevicesPane()
        case .permissions: PermissionsPane()
        case .screen: ScreenSharingPane()
        case .ai: AISettingsView()
        case .security: SecurityPane()
        case .notifications: NotificationsPane()
        case .otherMacs: OtherMacsPane()
        case .updates: Form { UpdatesSection() }
        case .about: AboutPane()
        }
    }
}

/// A binding to one host setting.
@MainActor
private func setting<T>(_ model: HostModel, _ key: WritableKeyPath<HostSettings, T>) -> Binding<T> {
    Binding(get: { model.settings[keyPath: key] }, set: { v in model.update { $0[keyPath: key] = v } })
}

private struct Caption: View {
    let text: Text
    init(_ text: Text) { self.text = text }
    init(_ key: LocalizedStringKey) { text = Text(key) }
    var body: some View { text.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

// MARK: - General

private struct GeneralPane: View {
    @EnvironmentObject var model: HostModel
    @EnvironmentObject var clipboard: ClipboardHistory
    @AppStorage(SessionExtras.shareKey) private var shareClipboard = true
    @State private var restart = CrashGuard.enabled
    @State private var name = ""

    private func applyName() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != model.settings.displayName { model.update { $0.displayName = trimmed } }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Open Open0 at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Toggle("Open Open0 again if it crashes", isOn: $restart)
                    .onChange(of: restart) { _, on in CrashGuard.enabled = on }
                Caption("Quitting keeps it closed; Force Quit counts as a crash. After three crashes in ten minutes it stays closed.")
                Picker("Keep this Mac awake", selection: setting(model, \.keepAwake)) {
                    Text("Only while a device is connected").tag(HostSettings.KeepAwake.never)
                    Text("Whenever it's plugged in").tag(HostSettings.KeepAwake.onPower)
                    Text("Always").tag(HostSettings.KeepAwake.always)
                }
            } header: {
                Text("Startup")
            } footer: {
                Caption("A Mac that is asleep can't be reached. The display may still turn off; connecting turns it back on. Closing a laptop's lid still makes it sleep.")
            }

            Section {
                TextField("Name shown to devices", text: $name, prompt: Text(verbatim: model.server?.systemName ?? "Mac"))
                    .onSubmit(applyName)
            } footer: {
                Caption("Your iPhone, iPad and other Macs show this name. Leave it empty to use this Mac's own name.")
            }

            Section("Appearance") { AppearanceSettings() }

            Section {
                Toggle("Share the clipboard with computers you connect to", isOn: $shareClipboard)
            } footer: {
                Caption("While a session is open, what you copy here can be pasted on the other computer, and what you copy there with Command-C can be pasted here. Text and pictures only, and passwords are never sent. The other computer must allow copy and paste in its Open0 settings.")
            }

            Section {
                Toggle("Keep a clipboard history", isOn: $clipboard.enabled)
            } footer: {
                Caption(Text("Remembers the last \(ClipboardHistory.max) things you copy, in the menu and in a session's toolbar, so you can put one back on the clipboard here and on a computer you're connected to. Kept in memory only, never saved to disk, and passwords are skipped."))
            }
        }
        .onAppear { name = model.settings.displayName }
        .onDisappear(perform: applyName)
    }
}

// MARK: - Connections

private struct ConnectionsPane: View {
    @EnvironmentObject var model: HostModel
    @State private var portText = ""
    @State private var copied = false
    @State private var settingRules = false

    private func applyPort() {
        guard let p = Int(portText), (1024...65535).contains(p) else { return }
        model.update { $0.port = UInt16(p) }
    }

    var body: some View {
        Form {
            if let snap = model.snapshot {
                Section {
                    status("Tailscale", "point.3.connected.trianglepath.dotted", on: snap.tailscaleActive,
                           detail: snap.tailscaleActive
                            ? String(localized: "\(snap.tailscale.shortName ?? snap.tailscale.ipv4 ?? "") · access set by your tailnet ACL")
                            : snap.tailscale.summary)
                    status(ConnectionMode.tailcat.label, "bolt.horizontal.circle", on: snap.tailcatActive,
                           detail: snap.tailcatActive ? String(localized: "Built in · pair once with a QR code") : String(localized: "Off"))
                }
            }

            Section {
                Picker("Connect using", selection: setting(model, \.mode)) {
                    Text("Automatic").tag(HostSettings.Mode.auto)
                    Text("Tailscale only").tag(HostSettings.Mode.tailscale)
                    Text("Direct only").tag(HostSettings.Mode.tailcat)
                    Text("Both").tag(HostSettings.Mode.both)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Caption(Text(modeHelp))
            }

            Section {
                Toggle("Also require my own Tailscale user", isOn: setting(model, \.onlyMyTailnetUser))
                    .disabled(Sandbox.active && !model.settings.onlyMyTailnetUser)
                if Sandbox.active {
                    Caption("Not available in the App Store version, which can't ask Tailscale who is connecting.")
                }
                Caption(Text("Turn this on if your tailnet is shared, so only devices signed in as \(model.snapshot?.tailscale.loginName ?? "you") can connect."))
                VStack(alignment: .leading, spacing: 6) {
                    Text("To restrict access in your tailnet policy, add this grant:").font(.caption)
                    Text(model.aclSnippet)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    HStack {
                        Button(copied ? String(localized: "Copied") : String(localized: "Copy")) { model.copy(model.aclSnippet); copied = true }
                        Button("Open Access Controls") { model.open("https://login.tailscale.com/admin/acls") }
                        Spacer()
                        if let ts = model.snapshot?.tailscale, ts.running {
                            Button("Set Up Rules…") { settingRules = true }
                                .sheet(isPresented: $settingRules) { TailscaleRulesSheet(status: ts, port: model.settings.port) }
                        }
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("Tailscale")
            } footer: {
                Caption(Text("Your tailnet ACL decides which devices can reach Open0 on port \(String(model.settings.port)). Tailscale's default policy allows all your own devices."))
            }

            Section("Advanced") {
                LabeledContent("Port") {
                    HStack {
                        TextField("7300", text: $portText)
                            .labelsHidden()
                            .frame(width: 80)
                            .onSubmit(applyPort)
                        if UInt16(portText) != model.settings.port {
                            Button("Apply", action: applyPort).controlSize(.small)
                                .disabled(!(1024...65535).contains(Int(portText) ?? 0))
                        }
                    }
                }
            }
        }
        .onAppear { portText = String(model.settings.port) }
    }

    private func status(_ title: String, _ symbol: String, on: Bool, detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 22).foregroundStyle(on ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            StatusDot(color: on ? .green : Color.secondary.opacity(0.4), symbol: on ? "checkmark.circle.fill" : "minus.circle")
        }
    }

    private var modeHelp: String {
        switch model.settings.mode {
        case .auto: return String(localized: "Uses Tailscale when it's running on this Mac. Otherwise uses Direct, which is built in. To use Direct as well, choose Both.")
        case .tailscale: return String(localized: "Only devices on your tailnet that your ACL allows.")
        case .tailcat: return String(localized: "Only devices paired with a QR code. No Tailscale account needed.")
        case .both: return String(localized: "Tailnet devices (ACL) and devices paired for Direct.")
        }
    }
}

// MARK: - Devices

private struct DevicesPane: View {
    @EnvironmentObject var model: HostModel
    @Environment(\.openWindow) private var openWindow
    @State private var removingAll = false

    var body: some View {
        Form {
            Section {
                let devices = model.snapshot?.devices ?? []
                if devices.isEmpty {
                    Text("No devices yet.").foregroundStyle(.secondary)
                }
                ForEach(devices) { d in
                    SettingsDeviceRow(device: d, days: model.settings.autoRevokeDays,
                                      inUse: model.snapshot?.session?.deviceID == d.id,
                                      listening: model.snapshot?.listening.contains(d.id) == true,
                                      setTerminal: { model.setTerminal($0, device: d) },
                                      setAsks: { model.setAsks($0, key: d.id, name: d.name) },
                                      setAutoAnswer: { model.setAutoAnswer($0, camera: $1, key: d.id, name: d.name) }) {
                        Task { await model.revoke(d) }
                    }
                }
            } header: {
                HStack {
                    Text("Paired devices")
                    Spacer()
                    Button {
                        openWindow(id: "pairing")
                        NSApp.activate(ignoringOtherApps: true)
                    } label: {
                        Label("Add a Device…", systemImage: "qrcode")
                    }
                    .controlSize(.small)
                    .disabled(!model.isRunning)
                }
            } footer: {
                Caption("Paired for Direct with a code. The bell lets a device answer this Mac's questions too, such as an AI app asking for access or a new device asking to connect; the first answer, here or there, wins.")
            }

            Section {
                let tailnet = model.snapshot?.tailnetDevices ?? []
                if tailnet.isEmpty {
                    Text("None yet. The first time a device on your tailnet connects, this Mac asks you.").foregroundStyle(.secondary)
                }
                ForEach(tailnet) { d in
                    TailnetDeviceRow(device: d, inUse: model.snapshot?.session?.tailnetKey == d.id,
                                     canAsk: d.canAsk(ownerLogin: model.snapshot?.tailscale.loginName),
                                     listening: model.snapshot?.listening.contains(d.id) == true,
                                     setAsks: { model.setAsks($0, key: d.id, name: d.name) },
                                     setAutoAnswer: { model.setAutoAnswer($0, camera: $1, key: d.id, name: d.name) }) { model.removeTailnet(d) }
                }
                Toggle(isOn: setting(model, \.trustMyTailnetDevices)) {
                    Text("Allow my own devices without asking")
                    Text("Devices signed in to Tailscale as you connect without the Allow question.")
                }
                .disabled(TailscaleDetector.canIdentifyPeers == false)
            } header: {
                Text("Allowed on your tailnet")
            } footer: {
                Caption("Your tailnet ACL decides which devices can reach this Mac. This Mac asks you before a new one can use it. A removed device forgets this Mac.")
            }

            Section {
                Picker("Remove devices not used for", selection: setting(model, \.autoRevokeDays)) {
                    Text("7 days").tag(7)
                    Text("14 days").tag(14)
                    Text("30 days").tag(30)
                    Text("60 days").tag(60)
                    Text("90 days").tag(90)
                    Text("Never").tag(0)
                }
                Caption("A device stays trusted as long as you keep using it. After this long without use, it's removed and has to scan a new code.")
                LabeledContent {
                    Button("Remove All…", role: .destructive) { removingAll = true }
                        .disabled(model.snapshot?.devices.isEmpty != false && model.snapshot?.tailnetDevices.isEmpty != false)
                } label: {
                    Text("Remove all devices")
                    Text("Paired devices need a new code; tailnet devices are asked about again.")
                }
                .confirmationDialog("Remove all devices?", isPresented: $removingAll) {
                    Button("Remove All", role: .destructive) { Task { await model.revokeAll() } }
                } message: {
                    Text("Paired devices need a new code; tailnet devices are asked about again.")
                }
            }

            Section {
                let history = model.snapshot?.history ?? []
                if history.isEmpty { Text("No sessions yet.").foregroundStyle(.secondary) }
                ForEach(history.prefix(50)) { HostHistoryRow(record: $0) }
            } header: {
                HStack {
                    Text("History")
                    Spacer()
                    Button("Clear") { model.clearHistory() }.controlSize(.small).disabled(model.snapshot?.history.isEmpty != false)
                }
            } footer: {
                Caption("Who connected, when, for how long, how and how well. Kept only on this Mac, newest first.")
            }

            if let logins = model.snapshot?.savedLogins, !logins.isEmpty {
                Section("Saved logins") {
                    LabeledContent(logins.count == 1 ? String(localized: "1 device saved this Mac's password") : String(localized: "\(logins.count) devices saved this Mac's password")) {
                        Button("Remove All") { model.removeSavedLogins() }
                    }
                    Text(Set(logins).sorted().joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    Caption("They can log in when this Mac is locked. Removing makes their saved passwords useless until saved again.")
                }
            }
        }
    }
}

private struct TailnetDeviceRow: View {
    let device: TailnetDevice
    let inUse: Bool
    let canAsk: Bool
    let listening: Bool
    let setAsks: (Bool) -> Void
    let setAutoAnswer: (Bool, Bool) -> Void
    let remove: () -> Void
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.info?.symbol ?? "network").frame(width: 22).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).lineLimit(1)
                Text([device.info?.summary, String(localized: "Used \(relative(device.lastActivity))")].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if inUse { Text("In use").font(.caption.weight(.semibold)).foregroundStyle(.green) }
            if canAsk || device.asks == true {
                AsksToggle(name: device.name, on: device.asks == true, listening: listening, set: setAsks)
            }
            if device.canAutoAnswer {
                AutoAnswerMenu(name: device.name, on: device.autoAnswer == true, camera: device.autoAnswerCamera == true, set: setAutoAnswer)
            } else {
                AutoAnswerUnavailable(name: device.name, unidentified: !InstallID.isValid(device.id))
            }
            Button(role: .destructive) { confirming = true } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Remove \(device.name)").accessibilityLabel("Remove \(device.name)")
        }
        .confirmationDialog("Remove \(device.name)?", isPresented: $confirming) {
            Button("Remove", role: .destructive, action: remove)
        } message: {
            Text("It forgets this Mac. If it connects again, this Mac asks you first.")
        }
    }
}

/// "Ask on this device": the bell. Filled and green while the device is listening now.
private struct AsksToggle: View {
    let name: String
    let on: Bool
    let listening: Bool
    let set: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: set)) {
            Image(systemName: on ? (listening ? "bell.badge.fill" : "bell.fill") : "bell")
        }
        .toggleStyle(.button).controlSize(.small)
        .help(on ? (listening ? String(localized: "\(name) answers this Mac's questions and is listening now")
                              : String(localized: "\(name) answers this Mac's questions when Open0 is open on it"))
                 : String(localized: "Ask on \(name) too"))
        .accessibilityLabel("Ask on \(name)")
    }
}

private struct HostHistoryRow: View {
    let record: ConnectionRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(record.deviceName).lineLimit(1)
                Spacer()
                Text(record.startedAt, format: .dateTime.month(.abbreviated).day().hour().minute()).foregroundStyle(.secondary)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = [Duration.seconds(record.seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)),
                     record.kind == .terminal ? String(localized: "Terminal") : String(localized: "Screen"),
                     record.via.label]
        if let fps = record.averageFPS { parts.append(String(localized: "\(Int(fps.rounded())) fps")) }
        if let mbps = record.averageMbps { parts.append(String(format: "%.1f Mbps", mbps)) }
        return parts.joined(separator: " · ")
    }
}

private struct SettingsDeviceRow: View {
    let device: PairedDevice
    let days: Int
    let inUse: Bool
    let listening: Bool
    let setTerminal: (Bool) -> Void
    let setAsks: (Bool) -> Void
    let setAutoAnswer: (Bool, Bool) -> Void
    let revoke: () -> Void
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.symbol).frame(width: 22).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).lineLimit(1)
                if let what = device.info?.summary { Text(verbatim: what).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Text(detail).font(.caption).foregroundStyle(expiringSoon ? .orange : .secondary)
            }
            Spacer()
            if inUse { Text("In use").font(.caption.weight(.semibold)).foregroundStyle(.green) }
            if TerminalShell.available {
                Toggle(isOn: Binding(get: { device.terminalAllowed == true }, set: setTerminal)) {
                    Label("Terminal", systemImage: "terminal")
                }
                .toggleStyle(.button).controlSize(.small)
                .help(device.terminalAllowed == true ? String(localized: "\(device.name) may open a terminal") : String(localized: "Let \(device.name) open a terminal"))
                .accessibilityLabel("Terminal for \(device.name)")
            }
            AsksToggle(name: device.name, on: device.asks == true, listening: listening, set: setAsks)
            AutoAnswerMenu(name: device.name, on: device.autoAnswer == true, camera: device.autoAnswerCamera == true, set: setAutoAnswer)
            Button(role: .destructive) { confirming = true } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Remove \(device.name)").accessibilityLabel("Remove \(device.name)")
        }
        .confirmationDialog("Remove \(device.name)?", isPresented: $confirming) {
            Button("Remove", role: .destructive, action: revoke)
        } message: {
            Text("It will need a new pairing code to connect again.")
        }
    }

    private var expiry: Date? { device.expiry(autoRevokeDays: days) }
    private var expiringSoon: Bool { expiry.map { $0.timeIntervalSinceNow < 3 * 86_400 } ?? false }
    private var detail: String {
        var parts = [String(localized: "Used \(relative(device.lastActivity))")]
        if let expiry { parts.append("expires \(relative(expiry))") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Permissions

private struct PermissionsPane: View {
    @EnvironmentObject var model: HostModel
    @State private var diskAccess = false

    var body: some View {
        Form {
            Section("macOS") {
                permission(String(localized: "Screen Recording"), String(localized: "to show your screen"), ok: model.screenRecordingOK) { model.requestScreenRecording() }
                permission(controlPermissionName, String(localized: "to control mouse and keyboard"), ok: model.accessibilityOK) { model.requestAccessibility() }
            }

            Section {
                Toggle("Copy, paste and exchange files", isOn: setting(model, \.shareClipboard))
                Toggle("Hear this Mac's sound", isOn: setting(model, \.shareAudio))
                Toggle("Resize a display while connected", isOn: setting(model, \.allowResize))
            } header: {
                Text("Connected devices may")
            } footer: {
                Caption("Nothing is copied or sent until the person asks for it, and never while this Mac is locked. Passwords copied from a password manager are never sent. Files go to Downloads.")
            }

            if TerminalShell.available {
                Section {
                    Toggle("Let devices on my tailnet open a terminal", isOn: setting(model, \.tailnetTerminal))
                    Caption("Off by default. A terminal can do anything you can do on this Mac, so turn this on only if you trust every device your tailnet ACL lets in. Paired devices have their own switch in the menu.")
                    HStack {
                        Text("Full Disk Access (optional)")
                        Spacer()
                        if diskAccess {
                            Label("On", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button("Show in Finder") { FullDiskAccess.showInFinder() }
                            Button("Open System Settings…") { FullDiskAccess.openSettings() }
                        }
                    }
                    Caption("macOS asks on this Mac before a terminal opens Documents, Desktop, Downloads and similar places, and the command waits until someone answers. To avoid that, turn on Open0 under Full Disk Access, then quit and reopen Open0. If it isn't listed, choose Show in Finder and drag Open0 into the list. Every device you let open a terminal can then read those places.")
                } header: {
                    Text("Terminal")
                }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        // Opening Settings alone must not add Open0 to the system's list.
        diskAccess = UserDefaults.standard.bool(forKey: "askedDiskAccess") && FullDiskAccess.check()
    }

    /// Recent macOS versions show the Accessibility permission as "Device Control and Data Access".
    private var controlPermissionName: String {
        if #available(macOS 27, *) { return String(localized: "Device Control and Data Access") }
        return String(localized: "Accessibility")
    }

    private func permission(_ title: String, _ why: String, ok: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
                .accessibilityLabel(ok ? "Allowed" : "Not allowed yet")
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button("Allow…", action: action).controlSize(.small) }
        }
    }
}

// MARK: - Screen Sharing

/// Named sets of bitrate, frame rate and size. Anything else is Custom.
enum QualityPreset: String, CaseIterable, Identifiable {
    case smooth, balanced, sharp, custom
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .smooth: "Smooth"
        case .balanced: "Balanced"
        case .sharp: "Sharp"
        case .custom: "Custom"
        }
    }

    var help: LocalizedStringKey {
        switch self {
        case .smooth: "For slow or relayed connections: 10 Mbps, 60 fps, up to 1920 px wide."
        case .balanced: "The default: 20 Mbps, 60 fps, up to 3024 px wide."
        case .sharp: "For fast networks: 40 Mbps, 60 fps, full resolution."
        case .custom: "Lower these on slow or relayed connections. Changes apply to the next connection."
        }
    }

    var values: (mbps: Int, fps: Int, width: Int)? {
        switch self {
        case .smooth: (10, 60, 1920)
        case .balanced: (20, 60, 3024)
        case .sharp: (40, 60, 8192)
        case .custom: nil
        }
    }

    static func matching(_ s: HostSettings) -> QualityPreset {
        allCases.first { p in p.values.map { $0.mbps == s.bitrateMbps && $0.fps == s.fps && $0.width == s.maxWidth } ?? false } ?? .custom
    }
}

private struct ScreenSharingPane: View {
    @EnvironmentObject var model: HostModel
    @State private var custom = false

    private var preset: QualityPreset { custom ? .custom : QualityPreset.matching(model.settings) }

    var body: some View {
        Form {
            Section {
                Picker("Quality", selection: Binding(get: { preset }, set: { p in
                    custom = p == .custom
                    if let v = p.values { model.update { $0.bitrateMbps = v.mbps; $0.fps = v.fps; $0.maxWidth = v.width } }
                })) {
                    ForEach(QualityPreset.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Caption(preset.help)
            }

            if preset == .custom {
                Section {
                    LabeledContent("Bitrate") {
                        HStack {
                            Slider(value: Binding(get: { Double(model.settings.bitrateMbps) },
                                                  set: { v in model.update { $0.bitrateMbps = Int(v) } }),
                                   in: 5...60, step: 5)
                            Text("\(model.settings.bitrateMbps) Mbps").monospacedDigit().frame(width: 70, alignment: .trailing)
                        }
                    }
                    Picker("Frame rate", selection: setting(model, \.fps)) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .pickerStyle(.segmented)
                    Picker("Max resolution", selection: setting(model, \.maxWidth)) {
                        Text("1920 px wide").tag(1920)
                        Text("2560 px wide").tag(2560)
                        Text("3024 px wide").tag(3024)
                        Text("Native").tag(8192)
                    }
                }
            }
        }
        .onAppear { custom = QualityPreset.matching(model.settings) == .custom }
    }
}

// MARK: - Security & Privacy

private struct SecurityPane: View {
    @EnvironmentObject var model: HostModel

    var body: some View {
        Form {
            Section {
                LockSettings()
            } header: {
                Text("Lock")
            } footer: {
                Caption("Asks before you control another computer, add a device, open Settings, or allow more access from the menu. It always asks again after this Mac's screen locks, which also ends sessions to other computers. Disconnecting or removing a device never asks.")
            }

            if let log = model.server?.auditLogURL {
                Section {
                    LabeledContent("Connection log") {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([log]) }
                    }
                } header: {
                    Text("Activity")
                } footer: {
                    Caption("Open0 keeps a record on this Mac of when devices and AI apps connect, pair, act or are turned away. It stays on this Mac and is never sent anywhere.")
                }
            }

            if Backend.current != nil {
                Section {
                    Toggle("Share anonymous usage", isOn: $model.shareUsage)
                } footer: {
                    Caption("Once a day: a random ID, app version, macOS version and device type. Turning it off deletes what was sent.")
                }
            }
        }
    }
}

// MARK: - Notifications

private struct NotificationsPane: View {
    @EnvironmentObject var model: HostModel

    var body: some View {
        Form {
            Section {
                Toggle("Show notifications", isOn: $model.notificationsOn)
                Toggle("Show who is connected on screen", isOn: $model.showInUseBar)
            } footer: {
                Caption("When a device connects, disconnects, pairs, is removed or is refused. They stay on this Mac.")
            }
            if Backend.current != nil {
                Section {
                    Toggle("Send access notices to phones that ask for them", isOn: setting(model, \.pushToPhones))
                }
            }
        }
    }
}

// MARK: - Other Macs

private struct OtherMacsPane: View {
    @EnvironmentObject var hosts: HostsModel
    @AppStorage(SessionModel.suggestKey) private var suggest = true
    @AppStorage("pinSessionToolbar") private var pinToolbar = false

    var body: some View {
        Form {
            Section {
                Toggle("Suggest quality changes", isOn: $suggest)
                Toggle("Keep the session toolbar pinned", isOn: $pinToolbar)
            } header: {
                Text("Sessions")
            } footer: {
                Caption("For when this Mac controls another one. Suggestions appear when the connection gets slower or faster.")
            }
            SyncSettings(hosts: hosts)
        }
    }
}

// MARK: - Updates and About

private struct UpdatesSection: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Section {
            HStack {
                status
                Spacer()
                if case .available = updater.state {
                    Button(updateTitle) { updater.updateNow() }.buttonStyle(.borderedProminent)
                } else if updater.source == .testFlight {
                    Button("Open TestFlight") { updater.updateNow() }
                } else {
                    Button("Check for Updates") { Task { await updater.check() } }.disabled(working)
                }
            }
            switch updater.source {
            case .direct:
                Toggle("Update automatically", isOn: $updater.automatic)
                Caption("Checks GitHub once a day and installs when nobody is connected and no terminal is open. Only versions signed by Open0's developer and checked by Apple are installed.")
                Toggle("Get beta updates", isOn: $updater.betas)
                Caption("Also offers release candidates: newer versions that are still being tested.")
            case .built:
                Caption("This copy wasn't signed for download, so it can't replace itself. Update Now opens the releases on GitHub.")
            case .appStore:
                Caption("Automatic updates are set in the App Store app, under Settings.")
            case .testFlight:
                Caption("TestFlight installs updates and has the automatic setting.")
            }
        } header: {
            Text("Updates")
        }
    }

    private var working: Bool {
        switch updater.state { case .checking, .working: return true; default: return false }
    }

    private var updateTitle: String { updater.source == .appStore ? String(localized: "Open App Store") : String(localized: "Update Now") }

    @ViewBuilder private var status: some View {
        switch updater.state {
        case .idle:
            Text(updater.lastCheck.map { String(localized: "Last checked \(relative($0))") } ?? String(localized: "Not checked yet")).foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small); Text("Checking…")
        case .upToDate: Label("Open0 is up to date", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .available(let v): Text("Version \(v) is available").fontWeight(.semibold)
        case .working(let what): ProgressView().controlSize(.small); Text(what)
        case .failed(let why): Text(why).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AboutPane: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Form {
            HStack(spacing: 14) {
                AppGlyph(size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open0").font(.title2.weight(.semibold))
                    Text("Version \(Updater.version) (\(Updater.build))").textSelection(.enabled)
                    Text(updater.source.label).foregroundStyle(.secondary)
                }
            }
            Section("Help") {
                Link("Website", destination: URL(string: "https://open0.dev/")!)
                Link("Email support", destination: URL(string: "mailto:support@open0.dev")!)
                Link("Privacy policy", destination: URL(string: "https://github.com/open0dev/open0/blob/main/PRIVACY.md")!)
                Link("Source code", destination: URL(string: "https://github.com/open0dev/open0")!)
            }
            // The store builds have no Updates pane.
            if !SettingsPane.updates.shown { UpdatesSection() }
        }
    }
}
