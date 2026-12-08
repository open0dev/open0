// SPDX-License-Identifier: Apache-2.0
// Bridges the host engine to SwiftUI.

import AppKit
import CoreGraphics
import PortholeCore
import PortholeHostKit
import ServiceManagement
import SwiftUI
import UserNotifications

@MainActor
final class HostModel: ObservableObject {
    @Published private(set) var snapshot: HostSnapshot?
    @Published private(set) var pairing: PairingInfo?
    @Published private(set) var pairingRequest: HostServer.PairingRequest?
    /// How the last pairing code ended.
    @Published private(set) var pairingResult: String?
    @Published private(set) var startError: String?
    @Published private(set) var screenRecordingOK = CGPreflightScreenCaptureAccess()
    @Published private(set) var accessibilityOK = InputInjector.hasAccessibility(prompt: false)
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var busy = false

    /// Local notifications on this Mac. Nothing is sent to a push service.
    @Published var notificationsOn = UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notificationsOn, forKey: "notifications") }
    }
    @Published var shareUsage = Usage.enabled {
        didSet { let on = shareUsage; Task { await Usage.setEnabled(on) } }
    }
    @Published var showInUseBar = UserDefaults.standard.object(forKey: "inUseBar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showInUseBar, forKey: "inUseBar"); updateInUseBar() }
    }
    private let inUseBar = InUseBarController()
    /// An AI app's bar sits under a device's and can't be turned off.
    private let aiBar = InUseBarController(row: 1)
    private let aiConsent = AIConsentController()
    private let deviceApproval = DeviceApprovalController()
    private let aiQuestion = AIQuestionController()
    private let aiHotKey = AIHotKey()
    private var askedAccessibility = false
    private var lastRefusalNotice = Date.distantPast

    let server: HostServer?
    private var permissionTimer: Timer?

    var permissionsOK: Bool { screenRecordingOK && accessibilityOK }
    var settings: HostSettings { snapshot?.settings ?? server?.settings ?? HostSettings() }
    var isRunning: Bool { snapshot?.running == true }

    #if DEBUG
    /// `-sampleHost YES`: made-up devices for screenshots (`SampleScreens`). Starts no server and saves nothing.
    static let sample = UserDefaults.standard.bool(forKey: "sampleHost")

    init(sample snapshot: HostSnapshot) {
        server = nil
        self.snapshot = snapshot
        screenRecordingOK = true
        accessibilityOK = true
    }
    #endif

    static func make() -> HostModel {
        #if DEBUG
        if sample { return HostModel(sample: .sample()) }
        #endif
        return HostModel()
    }

    init() {
        do {
            server = try HostServer()
        } catch {
            server = nil
            if case WireError.unexpected(let why) = error { startError = why } else {
                startError = String(localized: "Couldn't load Open0's settings: \(error.localizedDescription)")
            }
        }
        server?.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        // The app has a person to answer calls; the CLI doesn't say it.
        server?.hostsCalls = true
        CallNotifications.shared.install { [weak self] id in self?.callNotificationAction(id) }
        aiHotKey.action = { [weak self] in self?.stopAI() }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        startPermissionPolling()
        followScreenLock()
        CrashGuard.start()
        Updater.shared.start { [weak self] in self?.server?.isInUse == true }
        Task {
            await start()
            if CrashGuard.restarted, startError == nil {
                notify(String(localized: "Open0 restarted"), String(localized: "It stopped unexpectedly and is running again."))
                server?.announceRestart()
            }
        }
        Task {
            while Backend.current != nil {      // the Mac app stays open for days
                await FeatureFlags.refresh(platform: "macos")
                await Usage.countToday(platform: "macos", device: "mac")
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    // MARK: Engine

    func start() async {
        guard let server else { return }
        busy = true
        defer { busy = false }
        do {
            try await server.start()
            startError = nil
        } catch {
            startError = error.localizedDescription
        }
        refresh()
    }

    func restart() async {
        guard let server else { return }
        busy = true
        defer { busy = false }
        do {
            try await server.restart()
            startError = nil
        } catch {
            startError = error.localizedDescription
        }
        refresh()
    }

    func refresh() {
        snapshot = server?.snapshot()
        updateInUseBar()
        updateAI()
    }

    // MARK: AI apps

    private func updateAI() {
        let ai = snapshot?.ai
        aiBar.show(key: ai?.barKey) { AIInUseBar(status: ai!) { [weak self] in self?.stopAI() } }
        aiConsent.show(snapshot?.aiRequest) { [weak self] request, consent in self?.answerAI(request, consent) }
        aiQuestion.show(snapshot?.aiQuestion) { [weak self] question, yes in
            self?.server?.answerAIQuestion(question, yes: yes)
            self?.refresh()
        }
        aiHotKey.set(snapshot?.aiListening == true)
    }

    func stopAI() {
        server?.stopAI()
        refresh()
    }

    func answerAI(_ request: AIRequest, _ consent: AIConsent) {
        Task {
            // Remembering an app, or letting one use the mouse and keyboard, is more access: it asks like the rest.
            if consent == .always || request.scope == .control,
               !(await AppLock.shared.require(String(localized: "let \(request.peer.name) \(request.scope.ask)"))) {
                server?.answerAI(request, .deny)
                return refresh()
            }
            server?.answerAI(request, consent)
            refresh()
        }
    }

    func forgetAIApp(_ id: String) {
        server?.forgetAIApp(id: id)
        refresh()
    }

    /// Turning something on asks first; turning it off never does.
    /// Turning the check off is the risky way, so that's the one behind Touch ID.
    func setConfirmButtons(_ on: Bool) {
        Task {
            if !on, !(await AppLock.shared.require(String(localized: "let AI apps press buttons without asking"))) { return }
            update { $0.ai.confirmButtons = on }
        }
    }

    /// Commas between words; an empty list goes back to the defaults rather than asking about nothing.
    func setSensitiveWords(_ text: String) {
        let list = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let removing = !Set(settings.ai.sensitiveWords).isSubset(of: Set(list))
        Task {
            if removing, !(await AppLock.shared.require(String(localized: "let AI apps press buttons without asking"))) { return }
            update { $0.ai.sensitiveWords = list.isEmpty ? AISettings.defaultSensitiveWords : list }
        }
    }

    func setAI(_ key: WritableKeyPath<AISettings, Bool>, _ on: Bool) {
        Task {
            if on, !(await AppLock.shared.require(String(localized: "let AI apps use this Mac"))) { return }
            update { $0.ai[keyPath: key] = on }
        }
    }

    private func updateInUseBar() {
        // A call always shows: who is calling, or that a call is on, even with the bar turned off.
        let callShown = call.map { $0.phase != .idle } ?? false
        inUseBar.update(showInUseBar || callShown ? snapshot?.session : nil, call: call,
                        answer: { [weak self] video in self?.answerCall(video: video) }) { [weak self] in self?.disconnect() }
    }

    // MARK: Calls

    /// The current session's call, when the device takes calls (docs/VIDEO-CALL.md).
    @Published private(set) var call: CallModel?
    private let callWindow = CallWindowController()
    private let ringer = CallRinger()

    private func callEvent(_ e: CallLink.Event, _ s: SessionInfo) {
        if call == nil, let link = server?.currentCall { makeCall(link, s) }
        guard let call else { return }
        call.handle(e)
        switch e {
        case .ringing(let invite):
            ringer.ring()
            notifyCall(from: s.peerName, video: invite.video)
        case .started:
            ringer.stop()
            removeCallNotification()
            callWindow.show(call)
        case .declined, .ended:
            ringer.stop()
            removeCallNotification()
            callWindow.hide()
            server?.setCallBudget(0)
        case .calling, .peerState:
            break
        }
        updateInUseBar()
    }

    private func makeCall(_ link: CallLink, _ s: SessionInfo) {
        let c = CallModel(link: link, peerName: s.peerName, observe: false)
        let server = self.server
        c.media.onBudget = { server?.setCallBudget($0) }
        server?.onScreenSecond = { [weak c] cutting in
            Task { @MainActor in if let c, c.isLive { c.media.yield(screenCutting: cutting) } }
        }
        c.onPhase = { [weak self] _ in self?.updateInUseBar() }
        call = c
    }

    private func endCallModel() {
        ringer.stop()
        removeCallNotification()
        callWindow.hide()
        call?.media.stop()
        call = nil
        server?.onScreenSecond = nil
    }

    /// With the app lock on, answering asks for Touch ID first.
    func answerCall(video: Bool) {
        guard let call, case .ringing = call.phase else { return }
        ringer.stop()
        Task {
            guard await AppLock.shared.require(String(localized: "answer a call from \(call.peerName)")) else { return }
            await call.answer(video: video)
        }
    }

    static let callCategory = "call"
    private static let callNotification = "call.ringing"

    private func notifyCall(from name: String, video: Bool) {
        let content = UNMutableNotificationContent()
        content.title = video ? String(localized: "\(name) wants a video call") : String(localized: "\(name) wants a voice call")
        content.body = String(localized: "Answer from the bar at the top of the screen, or here.")
        content.categoryIdentifier = Self.callCategory
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.callNotification, content: content, trigger: nil))
    }

    private func removeCallNotification() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.callNotification])
    }

    /// From the notification's buttons.
    func callNotificationAction(_ id: String) {
        switch id {
        case "answer": answerCall(video: true)
        case "answerVoice": answerCall(video: false)
        case "decline": call?.decline()
        default: break
        }
    }

    /// "Answer calls automatically" for a device. Turning it on asks first, like other access; turning it off never does.
    func setAutoAnswer(_ on: Bool, camera: Bool, key: String, name: String) {
        Task {
            if on, !(await AppLock.shared.require(String(localized: "answer calls from \(name) automatically"))) { return }
            server?.setAutoAnswer(on, camera: camera, key: key)
            refresh()
        }
    }

    /// "Ask on this device": the device also gets this Mac's questions. Turning it on asks first, like other access.
    func setAsks(_ on: Bool, key: String, name: String) {
        Task {
            if on, !(await AppLock.shared.require(String(localized: "let \(name) answer this Mac's questions"))) { return }
            server?.setAsks(on, key: key)
            refresh()
        }
    }

    func setTerminal(_ on: Bool, device: PairedDevice) {
        // Taking access away never asks; giving it does.
        Task {
            if on, !(await AppLock.shared.require(String(localized: "let \(device.name) open a terminal"))) { return }
            server?.setTerminalAllowed(on, deviceID: device.id)
            refresh()
        }
    }

    private func handle(_ event: HostEvent) {
        switch event {
        case .pairingOpened(let info):
            pairing = info
        case .pairingClosed:
            if pairing?.kind == .tailcat { pairing = nil }
            if pairingResult == nil { pairingResult = String(localized: "This code can't be used any more.") }
            pairingRequest = nil
        case .pairingRequested(let r) where r.code.isEmpty:
            // A device on the tailnet, not a pairing code: asked in a panel of its own.
            deviceApproval.show(r) { [weak self] request, allow in self?.server?.answerPairing(request, allow: allow) }
        case .pairingRequested(let r):
            pairingRequest = r
            NSApp.activate(ignoringOtherApps: true)
        case .allowed(let name):
            notify(String(localized: "Allowed \(name)"), String(localized: "It can now use this Mac over Tailscale. Remove it in Settings › Devices."))
        case .paired(let name):
            pairingResult = String(localized: "\(name) is paired.")
            notify(String(localized: "Paired \(name)"), String(localized: "It can now connect to this Mac over Tailcat."))
        case .revoked(let name, let reason):
            notify(String(localized: "Removed \(name)"), reason)
        case .sessionStarted(let s):
            if let link = server?.currentCall, call?.link !== link { endCallModel(); makeCall(link, s) }
            notify(s.kind == .terminal ? String(localized: "\(s.peerName) opened a terminal on this Mac") : String(localized: "\(s.peerName) is controlling this Mac"),
                   String(localized: "Connected via \(s.viaName). Click the Open0 menu to disconnect."))
        case .error(let message):
            startError = message
        case .sessionEnded(let s):
            // The newest session wins: an older one ending leaves the current call alone.
            if server?.currentCall !== call?.link { endCallModel() }
            notify(String(localized: "\(s.peerName) disconnected"), String(localized: "It can no longer control this Mac until it connects again."))
        case .refused(let reason):
            // A peer can retry quickly, so show at most one a minute.
            if Date().timeIntervalSince(lastRefusalNotice) > 60 {
                lastRefusalNotice = Date()
                notify(String(localized: "Connection refused"), reason)
            }
        case .aiStarted(let s):
            notify(String(localized: "\(s.peer.name) connected to Open0"), String(localized: "An AI app can now use this Mac as you allowed. Press ⌃⌥⌘. to stop it."))
        case .aiEnded(let s):
            notify(String(localized: "\(s.peer.name) disconnected"), String(localized: "It can no longer use this Mac until it connects again."))
        case .aiRequested, .aiAsked:
            NSApp.activate(ignoringOtherApps: true)
        case .approvalAnswered(let r, let by, let allow):
            if r.kind == .device {
                notify(allow ? String(localized: "\(by) allowed \(r.from)") : String(localized: "\(by) didn't allow \(r.from)"),
                       String(localized: "Answered on \(by)."))
            }
        case .approvalClosed(let id):
            deviceApproval.close(id: id)
        case .call(let e, let s):
            callEvent(e, s)
        case .callAutoAnswered:
            break
        case .aiAction, .stateChanged:
            break
        }
        refresh()
    }

    // MARK: Actions

    func openPairing() async {
        guard let server else { return }
        do {
            pairing = try await server.openPairing()
            pairingResult = nil
        } catch {
            startError = error.localizedDescription
        }
    }

    func answerPairing(_ request: HostServer.PairingRequest, allow: Bool) {
        pairingRequest = nil
        server?.answerPairing(request, allow: allow)
    }

    func closePairing() async {
        if let r = pairingRequest { answerPairing(r, allow: false) }
        pairing = nil
        await server?.cancelPairing()
    }

    func revoke(_ device: PairedDevice) async {
        await server?.revoke(deviceID: device.id)
        refresh()
    }

    func removeTailnet(_ device: TailnetDevice) {
        server?.removeTailnetDevice(id: device.id)
        refresh()
    }

    func clearHistory() {
        server?.clearHistory()
        refresh()
    }

    /// Every device. Paired ones need a new code to connect again; tailnet ones are asked about again.
    func revokeAll() async {
        for d in snapshot?.devices ?? [] { await server?.revoke(deviceID: d.id) }
        for d in snapshot?.tailnetDevices ?? [] { server?.removeTailnetDevice(id: d.id) }
        refresh()
    }

    func removeSavedLogins() {
        server?.removeSavedLogins()
        refresh()
    }

    func disconnect() {
        server?.disconnectSession()
    }

    func update(_ change: (inout HostSettings) -> Void) {
        guard let server else { return }
        var s = settings
        change(&s)
        let new = s
        Task {
            do { try await server.updateSettings(new) } catch { startError = error.localizedDescription }
            refresh()
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            startError = String(localized: "Couldn't change the login item: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func followScreenLock() {
        let lock: @Sendable (Notification) -> Void = { _ in Task { @MainActor in AppLock.shared.lockNow() } }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: lock)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: lock)
        }
    }

    // MARK: Permissions

    func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            open("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")
        }
    }

    func requestAccessibility() {
        // The first click shows macOS's own prompt, which also adds Porthole to the list.
        // Opening Settings at the same time would compete with it, so that waits for the next click.
        if askedAccessibility {
            open("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
        } else {
            askedAccessibility = true
            _ = InputInjector.hasAccessibility(prompt: true)
        }
    }

    private func startPermissionPolling() {
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let sr = CGPreflightScreenCaptureAccess()
                let ax = InputInjector.hasAccessibility(prompt: false)
                if sr != self.screenRecordingOK { self.screenRecordingOK = sr }
                if ax != self.accessibilityOK { self.accessibilityOK = ax }
            }
        }
    }

    // MARK: Helpers

    func open(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    func copy(_ text: String) {
        // This Mac only, and clipboard managers are asked not to keep it: it may be a pairing link.
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(text, forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    private func notify(_ title: String, _ body: String) {
        guard notificationsOn else { return }
        let content = UNMutableNotificationContent()
        content.title = String(title.prefix(100))
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// A Tailscale policy grant limiting port access to the user's own devices.
    var aclSnippet: String {
        let user = snapshot?.tailscale.loginName ?? "you@example.com"
        let port = settings.port
        return """
        "grants": [
          {
            "src": ["\(user)"],
            "dst": ["\(user)"],
            "ip":  ["tcp:\(port)"]
          }
        ]
        """
    }
}
