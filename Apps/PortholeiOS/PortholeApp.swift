// SPDX-License-Identifier: Apache-2.0

import CoreSpotlight
import PortholeCore
import SwiftUI
import TipKit
import VisionKit

@main
struct PortholeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var hosts = HostsModel()
    @StateObject private var clipboard = ClipboardHistory()
    @State private var incomingLink: PairingInvite?
    @StateObject private var lock = AppLock.shared
    @ObservedObject private var premium = Premium.shared
    @State private var promptDue = true
    @State private var lockWindow = LockWindow()
    @Environment(\.scenePhase) private var phase

    init() {
        // Copies left by an earlier session.
        SessionExtras.emptyInbox()
        Incoming.emptyOutbox()
        SessionActivity.endLeftovers()
        AppTips.start()
        WatchBridge.shared.start()
        #if DEBUG
        // For screenshots and tests: open the demo at once.
        if let k = UserDefaults.standard.string(forKey: "demo") { HomeView.startDemo = SessionKind(rawValue: k) }
        #endif
    }

    private func cover(_ phase: ScenePhase) {
        // Hidden as soon as the app isn't in front, so the app switcher shows nothing.
        // Our own Face ID prompt also makes the app inactive; that is no reason to cover it.
        lockWindow.update(covered: lock.locked || (lock.policy.on && phase != .active && !lock.asking))
    }

    var body: some Scene {
        WindowGroup {
            HomeView(incomingLink: $incomingLink)
                .themed()
                .environmentObject(hosts)
                .environmentObject(clipboard)
                .onAppear { cover(phase) }
                #if DEBUG
                .onAppear { if HostsModel.samples { hosts.showSamples() } }
                #endif
                .onChange(of: lock.locked) { cover(phase) }
                // Widgets and the Watch follow Premium.
                .onChange(of: premium.keepsExtras) { hosts.publish(); WatchBridge.shared.settingChanged() }
                .onChange(of: phase) { _, now in
                    if now == .background { lock.left(); if !lock.asking { promptDue = true } }
                    if now == .active { lock.returned() }
                    cover(now)
                    if now == .active, lock.locked, promptDue {
                        promptDue = false       // once: after Cancel the Unlock button stays
                        Task { await lock.unlockApp() }
                    }
                }
                .onOpenURL { url in
                    if let link = OpenLink(url: url) { OpenRouter.shared.wanted = link }
                    else if let invite = PairingInvite(url: url) { incomingLink = invite }
                }
                .onReceive(hosts.$status) { WatchBridge.shared.statuses($0) }
                // Questions from Macs that chose this iPhone, while the app runs. Nothing stays open in the background.
                .onReceive(hosts.$hosts) { Approvals.listener.sync($0, active: phase != .background) }
                .onChange(of: phase) { _, now in Approvals.listener.sync(hosts.hosts, active: now != .background) }
                .onAppear { let h = hosts; WatchBridge.shared.refreshMacs = { [weak h] in h?.refreshStatus() } }
                .onContinueUserActivity(CSSearchableItemActionType) { a in
                    if let id = a.userInfo?[CSSearchableItemActivityIdentifier] as? String { OpenRouter.shared.wanted = OpenLink(mac: id, terminal: false) }
                }
        }
    }
}

extension PairingInvite: Identifiable {
    public var id: String { url.absoluteString }
}

// MARK: - Brand

struct AppGlyph: View {
    var size: CGFloat = 44
    var body: some View {
        Image("Logo")
            .resizable()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject var hosts: HostsModel
    @EnvironmentObject var clipboard: ClipboardHistory
    @ObservedObject private var router = OpenRouter.shared
    @ObservedObject private var lock = AppLock.shared
    @ObservedObject private var premium = Premium.shared
    @Binding var incomingLink: PairingInvite?
    @State private var showAdd = false
    @State private var showPrivacy = false
    @State private var showPaywall = false
    @State private var paywallReason: PaywallReason?
    @State private var pendingLink: PairingInvite?      // opened before Premium: added after it
    @State private var checkedLink: PairingInvite?
    @State private var showTutorial = false
    @State private var askDemo = false
    /// A Mac with both ways in and no choice made yet: which way to connect.
    @State private var askRoute: OpenRequest?
    @State private var active: OpenRequest?
    @State private var renaming: PairedHost?
    @State private var newName = ""
    @State private var savingPassword: PairedHost?
    @State private var info: PairedHost?
    @StateObject private var groups = MacGroupsStore()
    @State private var naming: GroupNaming?
    @State private var groupName = ""
    /// Before compact rows: true showed a list. Still read for people who set it (see MacLayout).
    static let listKey = "macs.list"
    #if DEBUG
    static var startDemo: SessionKind?
    #endif
    @AppStorage(MacLayout.key) private var layout = MacLayout.saved
    @Environment(\.appStyle) private var style
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var chipDot: CGFloat = 7
    @State private var onTailnet = TailscaleInterface.tailnetIPv4() != nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    /// One column at the accessibility text sizes: two cards side by side cut every name short.
    private var columns: [GridItem] {
        if typeSize.isAccessibilitySize { return [GridItem(.flexible(), alignment: .top)] }
        return [GridItem(.adaptive(minimum: vSize == .regular && hSize == .regular ? 220 : 160, maximum: 320), spacing: 14, alignment: .top)]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ApprovalsView(listener: Approvals.listener)
                    if !hosts.hosts.isEmpty {
                        tailnetChip
                        TipView(FasterTip())
                    }
                    if hosts.hosts.isEmpty {
                        emptyState
                    } else {
                        let sections = groups.value.sections(hosts.hosts, id: \.id)
                        if !sections.loose.isEmpty { grid(sections.loose) }
                        ForEach(sections.grouped, id: \.group.id) { section in
                            groupSection(section.group, section.items)
                        }
                    }
                    if #available(iOS 27, *) { HelpCard() }
                }
                .padding()
            }
            .background(style.background)
            .background { macKeys }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if !hosts.hosts.isEmpty { floatingBar }
                    if #available(iOS 27, *) { HelpBar() }
                }
            }
            .navigationTitle("Computers")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showPrivacy = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                        .keyboardShortcut(",")
                        .disabled(busy)
                }
            }
            .confirmationDialog("Try a demo Mac", isPresented: $askDemo, titleVisibility: .visible) {
                Button("Screen") { active = OpenRequest(host: DemoMac.host, kind: .screen) }
                Button("Terminal") { active = OpenRequest(host: DemoMac.host, kind: .terminal) }
            } message: { Text("It runs on this device and needs no connection.") }
            .modifier(AskRoute(request: $askRoute) { connect($0, via: $1) })
            .sheet(item: $info) { MacInfoSheet(host: $0).environmentObject(hosts).themed() }
            .fullScreenCover(isPresented: $showTutorial) {
                TutorialView(mode: hSize == .regular && vSize == .regular ? .direct : .trackpad) { showTutorial = false }
                    .preferredColorScheme(.dark)
            }
            .sheet(isPresented: $showPrivacy) { SettingsView { kind in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { active = OpenRequest(host: DemoMac.host, kind: kind) }      // after the sheet closes
                }.themed().environmentObject(hosts).environmentObject(clipboard) }
            .alert("Rename this computer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { host in
                TextField(host.macName ?? host.name, text: $newName)
                Button("Rename") { hosts.rename(host, to: newName) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in Text("Only changes the name in your list. Leave it empty to use the computer's own name.") }
            .alert(naming?.title ?? "", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { what in
                TextField("Group name", text: $groupName)
                Button(what.isNew ? String(localized: "Create") : String(localized: "Rename")) { nameGroup(what) }
                Button("Cancel", role: .cancel) {}
            } message: { what in
                if what.isNew { Text("Groups are kept on this device.") }
            }
            .sheet(item: $savingPassword) { SavePasswordSheet(host: $0).themed() }
            .sheet(isPresented: $showAdd) { AddMacView(initial: nil) }
            .sheet(item: $checkedLink) { AddMacView(initial: $0) }
            .sheet(isPresented: $showPaywall, onDismiss: {
                defer { pendingLink = nil }
                if Premium.shared.unlocked { checkedLink = pendingLink }
            }) { PaywallView(reason: paywallReason) }
            .onChange(of: incomingLink?.id, initial: true) { openLink() }
            .fullScreenCover(item: $active) { open in
                let model = { SessionModel(host: open.host, kind: open.kind, onConnected: { hosts.markConnected(open.host, device: $0, hostKey: $1, answeredAs: $2, via: $3) },
                                             onHostsTerminal: { hosts.setHostsTerminal($0, for: open.host) },
                                             onRemoved: { hosts.removedByMac(open.host) }) }
                Group {
                    switch open.kind {
                    case .screen: SessionView(model: model()).environmentObject(clipboard)
                    case .terminal: TerminalSessionView(model: model())
                    case .approve: EmptyView()      // answered in ApprovalsView, never opened as a session
                    }
                }
                .themedTint()
                .onDisappear { hosts.sessionClosed(open.host); hosts.refreshStatus() }
            }
            .task {
                #if DEBUG
                if let k = Self.startDemo { Self.startDemo = nil; active = OpenRequest(host: DemoMac.host, kind: k) }
                // `-pairLink porthole://…`: pairs without the Add sheet, for simulator runs where nobody can tap.
                if let link = UserDefaults.standard.string(forKey: "pairLink"), let url = URL(string: link),
                   let invite = PairingInvite(url: url), !hosts.hosts.contains(where: { $0.name == invite.hostName }) {
                    _ = try? await hosts.add(invite)
                }
                if UserDefaults.standard.string(forKey: "settings") != nil { showPrivacy = true }
                if UserDefaults.standard.string(forKey: "add") != nil { showAdd = true }
                #endif
                await FeatureFlags.refresh(platform: "ios")
                await Usage.countToday(platform: "ios", device: UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone")
                await PushModel.shared.start()
                hosts.refreshStatus()
            }
            .onChange(of: active?.id) { _, now in if now == nil { Incoming.emptyOutbox() } }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { onTailnet = TailscaleInterface.tailnetIPv4() != nil; hosts.sync(); if active == nil { hosts.refreshStatus() } }
                openWanted()
            }
            .onChange(of: router.wanted, initial: true) { openWanted() }
            .onChange(of: lock.locked) { openWanted() }
        }
    }

    private func open(_ host: PairedHost, _ kind: SessionKind) {
        Task {
            guard await allowed({ FreeTier.canOpen(host, kind: kind, among: hosts.hosts, premium: $0) }) else {
                let locked = FreeTier.isLocked(host, among: hosts.hosts, premium: false)
                return paywall(kind == .terminal && !locked ? .terminal : .locked(host.name))
            }
            if await AppLock.shared.allowConnection(to: host.name) {
                // Both work from here: Tailscale may first need the Mac to allow this device, Direct is already paired.
                if host.hasBothRoutes, host.preferredRoute == nil, TailscaleInterface.tailnetIPv4() != nil {
                    askRoute = OpenRequest(host: host, kind: kind)
                } else {
                    active = OpenRequest(host: host, kind: kind)
                }
            }
            else if lock.locked { router.wanted = OpenLink(mac: host.id, terminal: kind == .terminal) }      // after unlocking
        }
    }

    /// Keeps the way chosen for this Mac, then opens it that way.
    private func connect(_ request: OpenRequest, via route: ConnectionMode) {
        hosts.setPreferredRoute(route, for: request.host)
        let host = hosts.hosts.first { $0.id == request.host.id } ?? request.host
        active = OpenRequest(host: host, kind: request.kind)
    }

    /// From Siri, Spotlight, a widget or Control Center. Waits until the app is unlocked and in front.
    private func openWanted() {
        guard let w = router.wanted, scenePhase == .active, !lock.locked else { return }
        if #available(iOS 27, *), HelpModel.shared.phase != .idle { router.wanted = nil; return }       // never over a help session
        router.wanted = nil
        guard let host = hosts.hosts.first(where: { $0.id == w.mac }) else { return }
        if active?.host.id == host.id, active?.kind == (w.terminal ? .terminal : .screen) { return }     // already there
        if host.needsPairing { return add(pairing: host) }
        renaming = nil
        naming = nil
        askDemo = false
        (showAdd, showPrivacy, showPaywall, showTutorial, checkedLink, savingPassword, info) = (false, false, false, false, nil, nil, nil)
        let kind: SessionKind = w.terminal && host.noTerminal != true ? .terminal : .screen
        if active != nil {
            active = nil                    // one session at a time, as on the Mac
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { open(host, kind) }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { open(host, kind) }      // after any sheet has closed
        }
    }

    /// In a session every key belongs to the Mac.
    private var busy: Bool { active != nil || showAdd || showPrivacy || showPaywall || showTutorial || checkedLink != nil || savingPassword != nil || renaming != nil || info != nil || naming != nil }

    /// ⌘1 to ⌘9 open the first Macs, on iPads with a keyboard.
    private var macKeys: some View {
        ForEach(Array(hosts.hosts.prefix(9).enumerated()), id: \.element.id) { i, host in
            Button("Open \(host.name)") { if host.needsPairing { add(pairing: host) } else { open(host, .screen) } }
                .keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
                .disabled(busy)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    /// Without Premium, one computer is free: adding the first, or pairing it here when it came from iCloud.
    private func add(pairing host: PairedHost? = nil) {
        Task {
            if await allowed({ FreeTier.canAdd(hosts.hosts, pairing: host, premium: $0) }) { showAdd = true } else { paywall(.moreComputers) }
        }
    }

    private func openLink() {
        guard let link = incomingLink else { return }
        incomingLink = nil
        Task {
            if await allowed({ FreeTier.canAdd(hosts.hosts, premium: $0) }) { checkedLink = link } else { pendingLink = link; paywall(.moreComputers) }
        }
    }

    /// Asks StoreKit only when the free rules say no: asking can show an App Store sign-in, so free use never does.
    private func allowed(_ rule: (Bool) -> Bool) async -> Bool {
        if rule(Premium.shared.unlocked) { return true }
        return rule(await Premium.shared.check())
    }

    private func paywall(_ reason: PaywallReason?) {
        paywallReason = reason
        showPaywall = true
    }

    @ViewBuilder
    private func macMenu(_ host: PairedHost) -> some View {
        if host.usesTailscale && host.usesTailcat {
            Picker("Connect using", selection: Binding(get: { host.preferredRoute },
                                                       set: { hosts.setPreferredRoute($0, for: host) })) {
                Text("Automatic").tag(ConnectionMode?.none)
                Text("Tailscale").tag(ConnectionMode?.some(.tailscale))
                Text(ConnectionMode.tailcat.label).tag(ConnectionMode?.some(.tailcat))
            }
        }
        UnlockMenuItems(host: host) { savingPassword = host }
        Button { newName = host.name; renaming = host } label: { Label("Rename", systemImage: "pencil") }
        if premium.unlocked {
            groupMenu(host)
        } else {
            Button { paywall(.groups) } label: {
                Label("Move to Group", systemImage: "lock.fill")
                Text(PremiumBadge.menuLine(false))
            }
        }
        Button(role: .destructive) { groups.value.forget(host.id); hosts.remove(host) } label: {
            Label(hosts.syncOn ? String(localized: "Forget on All Devices") : String(localized: "Forget This Computer"), systemImage: "trash")
        }
    }

    private func grid(_ list: [PairedHost]) -> some View {
        LazyVGrid(columns: layout == .cards ? columns : [GridItem(.flexible(), alignment: .top)],
                  spacing: layout == .compact ? 8 : 14) {
            ForEach(list) { host in
                MacCard(host: host, status: hosts.status[host.id], layout: layout,
                        locked: FreeTier.isLocked(host, among: hosts.hosts, premium: premium.unlocked),
                        terminalLocked: !premium.unlocked, badges: premium.required) { kind in
                    if host.needsPairing { add(pairing: host); return }
                    open(host, kind)
                }
                    .contextMenu { macMenu(host) }
                    .overlay(alignment: layout == .compact && !typeSize.isAccessibilitySize ? .trailing : .topTrailing) {
                        Button { info = host } label: {
                            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Info for \(host.name)")
                    }
            }
        }
    }

    /// A header that folds the group away, then its computers.
    private func groupSection(_ group: MacGroup, _ list: [PairedHost]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(calm(.snappy)) { groups.value.toggle(group.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.bold))
                        .rotationEffect(.degrees(group.collapsed ? 0 : 90))
                        .foregroundStyle(.tint)
                    Text(group.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    Text(verbatim: "\(list.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(group.collapsed ? String(localized: "Shows its computers.") : String(localized: "Hides its computers."))
            .accessibilityAddTraits(.isHeader)
            .contextMenu {
                Button { groupName = group.name; naming = .rename(group) } label: { Label("Rename Group", systemImage: "pencil") }
                Button(role: .destructive) { withAnimation(calm()) { groups.value.delete(group.id) } } label: {
                    Label("Delete Group", systemImage: "folder.badge.minus")
                }
            }
            if !group.collapsed {
                if list.isEmpty {
                    Text("Touch and hold a computer to move it here.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(style.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                } else {
                    grid(list)
                }
            }
        }
    }

    /// Move into or out of a group, or start a new one with this computer in it.
    private func groupMenu(_ host: PairedHost) -> some View {
        let current = groups.value.group(of: host.id)
        return Menu {
            ForEach(groups.value.groups) { g in
                Button { withAnimation(calm()) { groups.value.move(host.id, to: g.id) } } label: {
                    if g.id == current?.id { Label(g.name, systemImage: "checkmark") } else { Text(g.name) }
                }
            }
            if current != nil {
                Button { withAnimation(calm()) { groups.value.move(host.id, to: nil) } } label: { Label("Remove from Group", systemImage: "folder.badge.minus") }
            }
            Divider()
            Button { groupName = ""; naming = .new(host.id) } label: { Label("New Group…", systemImage: "folder.badge.plus") }
        } label: {
            Label("Move to Group", systemImage: "folder")
            if premium.badge == false { Text(PremiumBadge.menuLine(false)) }
        }
    }

    private func nameGroup(_ what: GroupNaming) {
        withAnimation(calm()) {
            switch what {
            case .new(let hostID):
                if let g = groups.value.create(groupName) { groups.value.move(hostID, to: g.id) }
            case .rename(let g):
                groups.value.rename(g.id, to: groupName)
            }
        }
    }

    /// Green when Tailscale is on here; orange only when a Mac needs it.
    private var tailnetChip: some View {
        let needed = hosts.hosts.contains { $0.usesTailscale && !$0.usesTailcat }
        let color: Color = onTailnet ? style.ready : (needed ? .orange : .secondary)
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: chipDot, height: chipDot).accessibilityHidden(true)
            Text(onTailnet ? String(localized: "Tailscale on") : String(localized: "Tailscale off"))
                .font(.footnote.weight(.semibold))
        }
        .foregroundStyle(onTailnet ? Color.primary : color)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(color.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityHint(onTailnet ? String(localized: "Computers on your tailnet connect with no pairing.")
                                     : String(localized: "Computers paired for Direct still work."))
    }

    private var addLocked: Bool { premium.required && !FreeTier.canAdd(hosts.hosts, premium: premium.unlocked) }

    /// Main actions within thumb reach, tab-bar style: icon over a one-word label. Glass on iOS 26 and later.
    private var floatingBar: some View {
        HStack(spacing: 4) {
            Button { add() } label: { Label("Add", systemImage: "plus") }
                .buttonStyle(BarButtonStyle(primary: true))
                // One computer is free: past that, adding is Premium. Only shown locked, so the bar stays calm.
                .overlay(alignment: .topTrailing) {
                    if addLocked { PremiumBadge(unlocked: false, compact: true).background(.background, in: Capsule()).padding(6).accessibilityHidden(true) }
                }
                .keyboardShortcut("n")
                .disabled(busy)
                .accessibilityLabel("Add a computer")
                .accessibilityValue(addLocked ? PremiumBadge.spoken(false) : "")
            Button { askDemo = true } label: { Label("Demo", systemImage: "play.rectangle") }
                .buttonStyle(BarButtonStyle())
            Button { showTutorial = true } label: { Label("Practice", systemImage: "hand.tap") }
                .buttonStyle(BarButtonStyle())
                .accessibilityLabel("Practice gestures")
        }
        // Like the system tab bar: big text sizes show the large content viewer instead of growing the bar.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(maxWidth: 340)
        .padding(5)
        .panelGlass(Capsule(), interactive: true)
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            AppGlyph(size: 72).padding(.top, 40)
            Text("Control your computers from anywhere").font(.title3.weight(.semibold))
            Text("Install Open0 on your computer, then add it here. With Tailscale there's no pairing. Without it, scan a code once.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button { add() } label: {
                Label("Add a Computer", systemImage: "plus").frame(maxWidth: 260)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            demoButton
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }

    /// Free, and needs no Mac, network or Premium.
    private var demoButton: some View {
        Button { askDemo = true } label: { Label("Try a demo Mac", systemImage: "play.rectangle") }
            .buttonStyle(.bordered)
    }
}

/// One button of the home screen's floating bar: the icon over a caption, equal widths, one line.
private struct BarButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(BarLabelStyle())
            .foregroundStyle(primary ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity, minHeight: 48)
            .background { if primary { Capsule().fill(.tint) } }
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .accessibilityShowsLargeContentViewer()
    }
}

private struct BarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 2) {
            configuration.icon.font(.body.weight(.semibold)).imageScale(.medium).frame(height: 22)
            configuration.title.font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
    }
}

/// The name being asked for: a new group (with the computer that goes in it) or a rename.
enum GroupNaming: Identifiable {
    case new(String)
    case rename(MacGroup)
    var id: String {
        switch self {
        case .new(let host): "new-" + host
        case .rename(let g): g.id.uuidString
        }
    }
    var isNew: Bool { if case .new = self { true } else { false } }
    var title: String { isNew ? String(localized: "New Group") : String(localized: "Rename Group") }
}

/// Asks which way to connect to a Mac with both ways in (see `HomeView.open`). Its own type, so the home
/// view's long modifier chain still type-checks in reasonable time.
private struct AskRoute: ViewModifier {
    @Binding var request: OpenRequest?
    let choose: (OpenRequest, ConnectionMode) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: shown, titleVisibility: .visible, presenting: request) { r in
            Button(ConnectionMode.tailcat.label) { choose(r, .tailcat) }
            Button(ConnectionMode.tailscale.label) { choose(r, .tailscale) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Direct uses the pairing this device already has. With Tailscale, the computer asks to allow this device the first time. Open0 remembers your choice: change it in this computer's info.")
        }
    }

    private var title: String { request.map { String(localized: "Connect to \($0.host.name)") } ?? "" }
    private var shown: Binding<Bool> { Binding(get: { request != nil }, set: { if !$0 { request = nil } }) }
}

struct OpenRequest: Identifiable {
    let host: PairedHost
    let kind: SessionKind
    var id: String { host.id + kind.rawValue }
}

/// How the Macs home screen shows each Mac.
enum MacLayout: String, CaseIterable, Identifiable {
    case cards, list, compact
    var id: String { rawValue }
    static let key = "macs.layout"
    /// What people chose before there were three: the old list switch.
    static var saved: MacLayout { UserDefaults.standard.bool(forKey: HomeView.listKey) ? .list : .cards }

    var name: String {
        switch self {
        case .cards: String(localized: "Cards")
        case .list: String(localized: "List")
        case .compact: String(localized: "Compact")
        }
    }
    var symbol: String {
        switch self {
        case .cards: "square.grid.2x2"
        case .list: "list.bullet.rectangle"
        case .compact: "list.dash"
        }
    }
}

struct MacCard: View {
    @ScaledMetric(relativeTo: .body) private var iconSide: CGFloat = 46
    @ScaledMetric(relativeTo: .body) private var smallIconSide: CGFloat = 32
    @ScaledMetric(relativeTo: .caption2) private var badgeLift: CGFloat = 8
    let host: PairedHost
    var status: MacStatus? = nil
    var layout = MacLayout.cards
    /// Saved, but only the first computer opens without Premium.
    var locked = false
    /// The terminal needs Premium.
    var terminalLocked = false
    /// Premium is sold here, so its options carry a badge (PremiumTag). Builds from source show none.
    var badges = false
    let action: (SessionKind) -> Void
    @Environment(\.appStyle) private var style
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme

    /// Accent text on a faint accent fill is too dim in the dark: lighter there, for 4.5:1.
    private var lift: Double { scheme == .dark ? 0.3 : 0 }

    /// Grayed, and opens the paywall, when it needs Premium.
    private func needsPremium(_ kind: SessionKind) -> Bool { locked || (kind == .terminal && terminalLocked) }

    /// The terminal button carries the Premium badge: gray and locked, or green when included. A locked computer
    /// has one badge by its name instead.
    private func showsBadge(_ kind: SessionKind) -> Bool { badges && kind == .terminal && !locked }

    private func premiumValue(_ kind: SessionKind) -> String {
        showsBadge(kind) || needsPremium(kind) ? PremiumBadge.spoken(!needsPremium(kind)) : ""
    }

    private func badged(_ view: some View, _ kind: SessionKind, compact: Bool) -> some View {
        view
            .tint(needsPremium(kind) ? Color.gray : nil)
            .overlay(alignment: .topTrailing) {
                if showsBadge(kind) {
                    PremiumBadge(unlocked: !needsPremium(kind), compact: compact)
                        .background(style.surface, in: Capsule())       // stays readable over the button's edge
                        .offset(x: compact ? 6 : 4, y: -badgeLift)
                        .accessibilityHidden(true)                      // the button says it
                }
            }
    }

    private func openButton(_ title: LocalizedStringKey, _ name: LocalizedStringKey, _ symbol: String, _ kind: SessionKind) -> some View {
        badged(Button { action(kind) } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.callout.weight(.semibold))
                Text(title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .brightness(kind == .screen ? 0 : lift)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(.tint.opacity(kind == .screen ? 1 : 0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .foregroundStyle(kind == .screen ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
        }
        .buttonStyle(.plain)
        .hoverEffect(), kind, compact: false)
        .accessibilityLabel(name)
        .accessibilityValue(premiumValue(kind))
        .accessibilityHint(needsPremium(kind) ? String(localized: "Needs Open0 Premium.") : "")
    }

    /// "Tailscale · Used yesterday": the way it last went, or was chosen.
    private var statusLine: String {
        let route = host.shownRoute?.label
        let used = host.lastConnected.map { String(localized: "Used \($0.formatted(.relative(presentation: .named)))") }
            ?? (host.needsPairing ? String(localized: "From iCloud. Pair to connect") : String(localized: "Not used yet"))
        if locked { return route ?? "" }      // the Premium badge says why
        // Grey or red says why first; green needs no words.
        switch status {
        case .off(let why)?, .noAccess(let why)?: return [why, route].compactMap { $0 }.joined(separator: " · ")
        default: return [route, used].compactMap { $0 }.joined(separator: " · ")
        }
    }

    private var icon: some View { iconView(iconSide) }

    private func iconView(_ side: CGFloat) -> some View {
        Image(systemName: host.symbol)
            .font(.system(size: side * 0.56, weight: .regular))
            .foregroundStyle(.tint)
            .frame(width: side, height: side)
            .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: side * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }

    /// Icon-only Screen and Terminal buttons for compact rows. Names stay for VoiceOver and Large Content Viewer.
    private func smallButton(_ name: LocalizedStringKey, _ symbol: String, _ kind: SessionKind) -> some View {
        badged(Button { action(kind) } label: {
            Image(systemName: symbol).font(.callout.weight(.semibold))
                .brightness(kind == .screen ? 0 : lift)
                .frame(width: 44, height: 36)
                .background(.tint.opacity(kind == .screen ? 1 : 0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(kind == .screen ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(), kind, compact: true)
        .accessibilityLabel(name)
        .accessibilityValue(premiumValue(kind))
        .accessibilityHint(needsPremium(kind) ? String(localized: "Needs Open0 Premium.") : "")
        .accessibilityShowsLargeContentViewer { Label(name, systemImage: symbol) }
    }

    /// One line per Mac: icon, name, light, and icon buttons. Falls back to the list row at large text sizes.
    private var compactRow: some View {
        HStack(spacing: 10) {
            iconView(smallIconSide)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(host.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    if locked { PremiumBadge(unlocked: false) }
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    StatusLight(status: status).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    Text(statusLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if host.needsPairing {
                smallButton("Pair with \(host.name)", "qrcode", .screen)
            } else {
                if host.noTerminal != true { smallButton("Open terminal on \(host.name)", "terminal", .terminal) }
                smallButton("Open screen on \(host.name)", "display", .screen)
            }
        }
        .padding(.trailing, 34)     // room for the options button
    }

    private var lockedName: some View {
        Text(host.name).font(.headline).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
    }

    private var details: some View {
        Group {
            if locked {
                // Saved, waiting for Premium: gray name, and the badge.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { lockedName; PremiumBadge(unlocked: false) }
                    VStack(alignment: .leading, spacing: 4) { lockedName; PremiumBadge(unlocked: false) }
                }
            } else {
                Text(host.name).font(.headline).foregroundStyle(.primary).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
            }
            if let what = host.device?.summary { Text(verbatim: what).font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.8) }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                StatusLight(status: status).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                Text(statusLine).font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if host.needsPairing { openButton("Pair", "Pair with \(host.name)", "qrcode", .screen) } else { openButton("Screen", "Open screen on \(host.name)", "display", .screen) }
            if !host.needsPairing, host.noTerminal != true { openButton("Terminal", "Open terminal on \(host.name)", "terminal", .terminal) }
        }
    }

    private var listRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                icon
                VStack(alignment: .leading, spacing: 4) { details }.frame(minWidth: 150, alignment: .leading)
                Spacer(minLength: 8)
                buttons.frame(width: host.noTerminal == true ? 88 : 184).padding(.trailing, 34)     // room for the options button
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    icon
                    VStack(alignment: .leading, spacing: 4) { details }
                }
                .padding(.trailing, 34)
                buttons
            }
        }
    }

    var body: some View {
        let compact = layout == .compact && !typeSize.isAccessibilitySize
        let shape = RoundedRectangle(cornerRadius: compact ? 13 : 16, style: .continuous)
        Group {
            if compact {
                compactRow
            } else if typeSize.isAccessibilitySize {
                // Largest text: everything in one column, so names and status wrap instead of being cut.
                VStack(alignment: .leading, spacing: 10) {
                    icon.padding(.trailing, 34)
                    details
                    buttons
                }
            } else if layout != .cards {
                listRow
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    icon
                    details
                    buttons
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 6 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.surface, in: shape)
        .overlay { if let b = style.border { shape.strokeBorder(b, lineWidth: style.borderWidth) } }
        .shadow(color: .black.opacity(style.shadow ? 0.06 : 0), radius: 8, y: 3)
    }
}

// MARK: - Add a Mac

struct AddMacView: View {
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 64
    @EnvironmentObject var hosts: HostsModel
    @Environment(\.dismiss) private var dismiss
    let initial: PairingInvite?

    @State private var macName = ""
    @State private var pasted = ""
    @State private var status: String?
    @State private var failed = false
    @State private var busy = false
    @State private var showPaste = false
    @State private var showName = false
    @State private var pairingCode: String?
    @StateObject private var finder = MacFinder()
    private let onTailnet = TailscaleInterface.tailnetIPv4() != nil
    @Environment(\.appStyle) private var style

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let initial {
                        linkConfirmation(initial)
                    } else {
                        if onTailnet && (finder.searching || finder.canSearch) { foundMacs }
                        scanForm
                        nameForm
                    }

                    if let pairingCode, busy {
                        Text(pairingCode).font(.system(size: codeSize, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.4)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel(pairingCode.map(String.init).joined(separator: " "))
                    }
                    if let status {
                        Label(status, systemImage: failed ? "exclamationmark.triangle.fill" : (busy ? "hourglass" : "checkmark.circle.fill"))
                            .font(.callout)
                            .foregroundStyle(failed ? .orange : (busy ? .secondary : .green))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .background(style.background)
            .task { if initial == nil, onTailnet { await finder.search(hosts) } }
            .navigationTitle("Add a Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.large])
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
    }

    // Tailscale: Macs that answer on the tailnet need no code. Access is decided by the tailnet ACL.
    private var foundMacs: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("Found on your tailnet · no code needed")
                Spacer()
                if finder.searching { ProgressView() } else {
                    Button("Search again") { Task { await finder.search(hosts) } }.font(.footnote)
                }
            }
            if !finder.searching, finder.found.isEmpty {
                Text("No other computers with Open0 found. Macs need Open0 0.3.3 or later from GitHub to find others.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(finder.found) { mac in
                    HStack(spacing: 12) {
                        Image(systemName: mac.symbol).foregroundStyle(.tint).frame(width: 28).accessibilityHidden(true)
                        Text(mac.name).lineLimit(1)
                        Spacer()
                        Button("Add") {
                            run(String(localized: "Connecting to \(mac.name)…")) { try await hosts.addTailnetMac(name: mac.endpoint) }
                        }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small)
                        .disabled(busy)
                        .accessibilityLabel("Add \(mac.name)")
                    }
                    .padding(.horizontal, 14).frame(minHeight: 52)
                    if mac.id != finder.found.last?.id { Divider().padding(.leading, 54) }
                }
            }
            .background(style.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    // Tailcat: scan once; stays trusted while used.
    private var scanForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(onTailnet ? "Or scan the code on your computer" : "Scan the code on your computer")
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                QRScannerView { text in
                    if !busy, let invite = PairingInvite(string: text) { add(invite) }
                }
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.tint.opacity(0.4), lineWidth: 2))
            }
            Text("On your computer, open the Open0 menu and choose **Add Device**.")
                .font(.footnote).foregroundStyle(.secondary)
            DisclosureGroup("Paste a link instead", isExpanded: $showPaste) {
                HStack {
                    TextField("porthole://pair?…", text: $pasted)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Add") {
                        if let invite = PairingInvite(string: pasted) { add(invite) } else { fail(String(localized: "That isn't an Open0 link.")) }
                    }
                    .disabled(busy || pasted.isEmpty)
                }
                .padding(.top, 6)
            }
            .font(.footnote)
            LinuxSetup(expanded: Self.startLinux).font(.footnote)
        }
    }

    /// `-add linux` in Debug builds opens this screen with the Linux steps showing, for screenshots.
    private static var startLinux: Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "add") == "linux"
        #else
        return false
        #endif
    }

    // Tailscale: type the Mac's name.
    private var nameForm: some View {
        DisclosureGroup(isExpanded: $showName) {
            VStack(alignment: .leading, spacing: 10) {
                if !onTailnet {
                    Label("Turn on Tailscale on this device first.", systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                }
                TextField("studio  or  studio.example.ts.net", text: $macName)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit(addByName)
                Text("No pairing. Your tailnet's access rules decide who can connect.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button(action: addByName) {
                    Text(busy ? String(localized: "Connecting…") : String(localized: "Add Computer")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(busy || macName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.top, 8)
        } label: {
            Text("Type a computer name or Tailscale address").font(.callout)
        }
    }

    private func linkConfirmation(_ invite: PairingInvite) -> some View {
        VStack(spacing: 14) {
            AppGlyph(size: 64)
            Text("Add \(invite.hostName)?").font(.title3.weight(.semibold))
            Text(invite.isTailcatPairing ? String(localized: "This pairs for Direct. The link works once and expires in a few minutes.")
                                         : String(localized: "Open0 checks that it is on your tailnet. Add it only if you trust where this link came from."))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { add(invite) } label: { Text(busy ? String(localized: "Connecting…") : String(localized: "Add Computer")).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(busy)
        }
    }

    private func addByName() {
        let name = macName
        run(String(localized: "Connecting to \(name)…")) { try await hosts.addTailnetMac(name: name) }
    }

    private func add(_ invite: PairingInvite) {
        run(invite.isTailcatPairing ? String(localized: "Pairing with \(invite.hostName)…") : String(localized: "Connecting to \(invite.hostName)…")) {
            try await hosts.add(invite) { code in
                pairingCode = code
                status = String(localized: "Allow it on the computer if it shows the same code.")
            }
        }
    }

    private func run(_ message: String, _ work: @escaping () async throws -> PairedHost) {
        busy = true
        failed = false
        pairingCode = nil
        status = message
        Task {
            do {
                let host = try await work()
                busy = false
                status = String(localized: "Added \(host.name).")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                try? await Task.sleep(for: .milliseconds(800))
                dismiss()
            } catch {
                fail(SessionModel.describe(error))
            }
        }
    }

    private func fail(_ message: String) {
        busy = false
        failed = true
        status = message
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                           qualityLevel: .balanced, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        DispatchQueue.main.async { try? vc.startScanning() }
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item, let text = code.payloadStringValue { onCode(text) }
            }
        }
    }
}
