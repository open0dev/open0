// SPDX-License-Identifier: Apache-2.0
// Settings: Premium on top, then short pages grouped by what people come to do.

import PortholeCore
import SwiftUI

struct SettingsView: View {
    /// Closes Settings and opens the demo Mac.
    var openDemo: (SessionKind) -> Void = { _ in }

    @EnvironmentObject private var hosts: HostsModel
    @ObservedObject private var premium = Premium.shared
    @ObservedObject private var lock = AppLock.shared
    @ObservedObject private var push = PushModel.shared
    @AppStorage(AppStyle.key) private var style = AppStyle.standard
    @State private var showPaywall = false
    @State private var paywallReason: PaywallReason?
    @State private var path: [SettingsPage] = Self.startPath
    @Environment(\.dismiss) private var dismiss

    /// `-settings appearance` (or siri, sessions) in Debug builds opens that page, for screenshots.
    private static var startPath: [SettingsPage] {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "settings") == "appearance" { return [.appearance] }
        if UserDefaults.standard.string(forKey: "settings") == "siri" { return [.siri] }
        if UserDefaults.standard.string(forKey: "settings") == "sessions" { return [.sessions] }
        #endif
        return []
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if premium.required { premiumCard }

                Section {
                    link(.appearance, "Appearance", "paintpalette.fill", .indigo, value: style.name)
                    link(.sessions, "Sessions", "display", Color(red: 0, green: 0.42, blue: 0.28))
                    link(.security, "Security & Privacy", "lock.fill", Color(white: 0.24),
                         value: lock.policy.on ? AppLock.methodName : nil)
                    if Backend.current != nil {
                        link(.notifications, "Notifications", "bell.badge.fill", .red,
                             value: push.on ? String(localized: "On") : String(localized: "Off"))
                    }
                }
                Section {
                    link(.siri, "Siri, Widgets & Lock Screen", "square.grid.2x2.fill", .blue, premium: premium.badge)
                    // Turning sync on needs Premium. Once on, it stays on (and can be turned off) without it.
                    if SyncStore.shared != nil {
                        let syncLocked = !premium.unlocked && !hosts.syncOn
                        link(.iCloud, "iCloud", "icloud.fill", Color(red: 0.25, green: 0.56, blue: 0.95),
                             value: hosts.syncOn ? String(localized: "On") : String(localized: "Off"),
                             premium: premium.required ? !syncLocked : nil)
                            .premiumGate(.sync, locked: syncLocked) { paywallReason = .sync; showPaywall = true }
                    }
                }
                Section {
                    link(.help, "Help & Tips", "questionmark.circle.fill", .teal)
                    link(.about, "About", "info.circle.fill", .gray, value: AppInfo.shortVersion)
                }
            }
            .themedForm()
            .navigationDestination(for: SettingsPage.self) { page in
                Group {
                    switch page {
                    case .appearance: AppearancePage()
                    case .sessions: SessionsPage()
                    case .security: SecurityPage()
                    case .notifications: NotificationsPage()
                    case .siri: SiriPage()
                    case .iCloud: Form { SyncSettings(hosts: hosts) }.themedForm()
                    case .help: HelpTipsPage { kind in dismiss(); openDemo(kind) }
                    case .about: AboutPage()
                    }
                }
                .navigationTitle(page.title)
            }
            .sheet(isPresented: $showPaywall, onDismiss: { paywallReason = nil }) { PaywallView(reason: paywallReason) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func link(_ page: SettingsPage, _ title: LocalizedStringKey, _ symbol: String, _ color: Color, value: String? = nil,
                      premium: Bool? = nil) -> some View {
        NavigationLink(value: page) { SettingsLabel(title: title, symbol: symbol, color: color, value: value, premium: premium) }
    }

    private var premiumCard: some View {
        Section {
            Button { showPaywall = true } label: {
                HStack(spacing: 14) {
                    AppGlyph(size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open0 Premium").font(.headline)
                        Text(premiumLine).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).opacity(0.8)
                }
                .foregroundStyle(.white)
                .padding(.vertical, 6)
            }
            .listRowBackground(LinearGradient(colors: [Color(red: 0.04, green: 0.54, blue: 0.36), Color(red: 0.01, green: 0.25, blue: 0.16)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
            .accessibilityLabel(premium.plan == .none ? String(localized: "Open0 Premium") : String(localized: "Manage Premium"))
        }
    }

    private var premiumLine: String {
        switch premium.plan {
        case .none: String(localized: "Your computers, from anywhere")
        case .yearly: String(localized: "You have Premium")
        case .lifetime: String(localized: "You have Premium for life")
        }
    }
}

enum SettingsPage: Hashable {
    case appearance, sessions, security, notifications, siri, iCloud, help, about

    var title: LocalizedStringKey {
        switch self {
        case .appearance: "Appearance"
        case .sessions: "Sessions"
        case .security: "Security & Privacy"
        case .notifications: "Notifications"
        case .siri: "Siri, Widgets & Lock Screen"
        case .iCloud: "iCloud"
        case .help: "Help & Tips"
        case .about: "About"
        }
    }
}

// MARK: - Pages

private struct SessionsPage: View {
    @EnvironmentObject private var clipboard: ClipboardHistory
    @ObservedObject private var premium = Premium.shared
    @AppStorage(SessionView.defaultPointerKey) private var defaultPointer = ""
    @AppStorage(TrackpadLayout.key) private var trackpad = false
    @AppStorage(SessionView.autoKeyboardKey) private var autoKeyboard = true
    @AppStorage(SessionModel.suggestKey) private var suggest = true
    @AppStorage(SessionModel.cellularKey) private var cellular = QualityLevel.high.rawValue
    @AppStorage(SessionView.pinKey) private var pinControls = false
    @AppStorage(SessionView.laptopKey) private var laptop = true
    @AppStorage(SessionView.hingeKey) private var hasHinge = false

    var body: some View {
        Form {
            Section {
                Picker("Start with", selection: $defaultPointer) {
                    Text("Automatic").tag("")
                    Text("Trackpad").tag(PointerMode.trackpad.rawValue)
                    Text("Touch").tag(PointerMode.direct.rawValue)
                }
                Toggle("Show on-screen trackpad", isOn: $trackpad)
            } header: {
                Text("Pointer")
            } footer: {
                Text("Automatic uses touch where there is room, as on an iPad, and the trackpad otherwise. You can switch in any session.")
            }
            Section {
                Toggle("Open keyboard for text fields", isOn: $autoKeyboard)
            } header: {
                Text("Keyboard")
            } footer: {
                Text("The keyboard opens when you click something to type in on the Mac. Needs Open0 for Mac 0.3.2 or later from GitHub; the Mac App Store version can't tell.")
            }
            Section {
                Toggle("Suggest quality changes", isOn: $suggest)
                Picker("On cellular data", selection: $cellular) {
                    Text("Same as Wi-Fi").tag(QualityLevel.high.rawValue)
                    Text(QualityLevel.balanced.title).tag(QualityLevel.balanced.rawValue)
                    Text(QualityLevel.low.title).tag(QualityLevel.low.rawValue)
                }
            } header: {
                Text("Picture")
            } footer: {
                Text("Sessions on cellular data or a hotspot start at this quality, to use less data.")
            }
            Section {
                Toggle("Keep controls open", isOn: $pinControls)
                Toggle(isOn: $clipboard.enabled.premium(premium.unlocked)) {
                    HStack { Text("Keep a clipboard history"); PremiumTag() }
                }
                .premiumGate(.clipboard)
            } header: {
                Text("Controls")
            } footer: {
                Text("Remembers what you paste or copy to a computer while connected, so you can send a past item again from the session controls. Kept in memory only, never saved to disk.")
            }
            if hasHinge {
                Section("iPhone Duo") { Toggle("Nano mode when half folded", isOn: $laptop) }
            }
        }
        .themedForm()
    }
}

private struct SecurityPage: View {
    @EnvironmentObject private var hosts: HostsModel
    @State private var usage = Usage.enabled
    @State private var removed = 0       // redraws the list after a removal

    private var saved: [PairedHost] { _ = removed; return hosts.hosts.filter { UnlockStore.isSaved($0.id) } }

    var body: some View {
        Form {
            Section {
                LockSettings()
            } footer: {
                Text("Opening Open0 asks for \(AppLock.methodName), or your passcode. The time counts from when you leave the app. The picture is hidden in the app switcher while this is on.")
            }
            if !saved.isEmpty {
                Section {
                    ForEach(saved) { host in
                        LabeledContent(host.name) {
                            Button("Remove", role: .destructive) { UnlockStore.remove(host.id); removed += 1 }
                                .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("Saved computer passwords")
                } footer: {
                    Text("Kept on this device only, and read with \(AppLock.methodName) each time. To save or change one, use a computer's menu on the home screen.")
                }
            }
            if Backend.current != nil {
                Section {
                    Toggle("Share anonymous usage", isOn: $usage)
                        .onChange(of: usage) { _, on in Task { await Usage.setEnabled(on) } }
                } footer: {
                    Text("Once a day: a random ID, app version, iOS version and device type. Never your computers, network or screen. Turning it off deletes what was sent.")
                }
            }
        }
        .themedForm()
    }
}

private struct NotificationsPage: View {
    @ObservedObject private var push = PushModel.shared

    var body: some View {
        Form {
            Section {
                Toggle("Notify me about my computers", isOn: Binding(
                    get: { push.on },
                    set: { on in Task { if on { await push.turnOn() } else { await push.turnOff() } } }))
                    .disabled(!push.available)
                if let m = push.message { Text(m).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("When a device connects to, or is paired with, a computer you have connected to since turning this on. Messages never name the computer or the device.")
            }
        }
        .themedForm()
    }
}

private struct SiriPage: View {
    @EnvironmentObject private var hosts: HostsModel
    @AppStorage(SystemLinks.key) private var systemLinks = true
    @AppStorage(SessionActivity.key) private var liveActivity = true
    @AppStorage(WatchBridge.answersKey) private var watchAnswers = true
    @ObservedObject private var watch = WatchBridge.shared
    @ObservedObject private var premium = Premium.shared

    var body: some View {
        Form {
            if watch.paired {
                Section {
                    Toggle(isOn: $watchAnswers.premium(premium.keepsExtras)) {
                        HStack { Text("Answer from Apple Watch"); PremiumTag(unlocked: premium.keepsExtras) }
                    }
                    .onChange(of: watchAnswers) { watch.settingChanged() }
                    .premiumGate(.watch, locked: !premium.keepsExtras)
                } footer: {
                    Text("Your Watch shows your computers and who is connected, and can end sessions. With this on, it can also answer when a computer asks. Allow needs your Watch unlocked and on your wrist.")
                }
            }
            Section {
                Toggle(isOn: $systemLinks.premium(premium.keepsExtras)) {
                    HStack { Text("Show my computers in Siri, Spotlight and widgets"); PremiumTag(unlocked: premium.keepsExtras) }
                }
                .onChange(of: systemLinks) { hosts.publish() }
                .premiumGate(.widgets, locked: !premium.keepsExtras)
                Toggle(isOn: $liveActivity.premium(premium.unlocked)) {
                    HStack { Text("Show sessions on the Lock Screen"); PremiumTag() }
                }
                .premiumGate(.lockScreen)
            } footer: {
                Text("Only the names of your computers and when you used them, kept on this device. Opening one still asks for your lock. The Lock Screen leaves out the name while the lock is on.")
            }
        }
        .themedForm()
    }
}

private struct HelpTipsPage: View {
    let openDemo: (SessionKind) -> Void
    @State private var practicing = false
    @State private var gettingHelp = false
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    var body: some View {
        Form {
            Section {
                Button { practicing = true } label: { Label("Practice gestures", systemImage: "hand.draw") }
                Button { openDemo(.screen) } label: { Label("Try a demo Mac", systemImage: "play.rectangle") }
                Button { openDemo(.terminal) } label: { Label("Try a demo terminal", systemImage: "terminal") }
            } footer: {
                Text("It runs on this device and needs no connection.")
            }
            if #available(iOS 27, *), ScreenSource.isAvailable {
                Section {
                    Button { gettingHelp = true } label: { Label("Get help", systemImage: "person.2.wave.2") }
                } footer: {
                    Text("Show this iPhone's screen to someone on a Mac")
                }
            }
            Section {
                Link(destination: URL(string: "https://open0.dev/")!) { Label("Website", systemImage: "safari") }
                Link(destination: URL(string: "mailto:support@open0.dev")!) { Label("Email support", systemImage: "envelope") }
            }
        }
        .themedForm()
        .fullScreenCover(isPresented: $practicing) {
            TutorialView(mode: hSize == .regular && vSize == .regular ? .direct : .trackpad) { practicing = false }
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $gettingHelp) {
            if #available(iOS 27, *) { HelpView() }
        }
    }
}

private struct AboutPage: View {
    @AppStorage(Surprises.key) private var surprises = true

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    AppGlyph(size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open0").font(.title2.weight(.semibold))
                        Text("Version \(AppInfo.version)").foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                LabeledContent("Installed from", value: AppInfo.source.rawValue)
            }
            Section {
                Link("Website", destination: URL(string: "https://open0.dev/")!)
                Link("Email support", destination: URL(string: "mailto:support@open0.dev")!)
                Link("Privacy policy", destination: URL(string: "https://github.com/open0dev/open0/blob/main/PRIVACY.md")!)
                Link("Source code", destination: URL(string: "https://github.com/open0dev/open0")!)
            }
            Section {
                Toggle("Surprises", isOn: $surprises)
                if surprises {
                    hint("hand.raised.fingers.spread", "In a session, spread five fingers over the picture. Read the name again.")
                    hint("arrow.up.arrow.down", "Three fingers remember an old code: ↑ ↑ ↓ ↓ ← →. Do it again to undo it.")
                    hint("applewatch", "On Apple Watch, hold the stop button when no one is connected.")
                }
            } header: {
                Text("Hidden in Open0")
            } footer: {
                Text("They only change what this device shows. The computer never sees them.")
            }
        }
        .themedForm()
    }
}

private extension AboutPage {
    func hint(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        Label { Text(text).font(.callout).foregroundStyle(.secondary) } icon: {
            Image(systemName: symbol).foregroundStyle(.tint)
        }
    }
}

enum AppInfo {
    enum Source: String {
        case store = "App Store", testFlight = "TestFlight", development = "Development build"
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    static var shortVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }

    /// Read from the app itself. Asking StoreKit could show a sign-in box.
    static var source: Source {
        #if targetEnvironment(simulator)
        return .development
        #else
        return source(hasProfile: Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil,
                      receipt: Bundle.main.appStoreReceiptURL?.lastPathComponent)
        #endif
    }

    /// Only builds that didn't come through Apple keep a provisioning profile.
    static func source(hasProfile: Bool, receipt: String?) -> Source {
        if hasProfile { return .development }
        return receipt == "sandboxReceipt" ? .testFlight : .store
    }
}
