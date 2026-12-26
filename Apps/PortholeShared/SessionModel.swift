// SPDX-License-Identifier: Apache-2.0
// One live session: connect, receive video, send input, measure latency/path.

import Foundation
import PortholeCore
#if os(iOS)
import UIKit
#endif

enum PointerMode: String, CaseIterable, Identifiable {
    case trackpad = "Trackpad"
    case direct = "Touch"
    var id: String { rawValue }
}

enum TerminalEvent {
    case reset              // a new connection: start from an empty screen
    case replay(Data)       // past output: show it, but don't answer queries in it
    case output(Data)
}

@MainActor
final class SessionModel: ObservableObject {
    enum State: Equatable {
        case connecting
        case connected
        case ended(String)
    }

    @Published var state: State = .connecting {
        didSet {
            guard case .ended = state else { return }
            recordHistory()
            // However the session ended (the Mac refused, the shell exited, the connection dropped), its call ends
            // with it: the camera and microphone never outlive the session.
            call?.close()
            call = nil
        }
    }
    /// The Mac is asking its person whether this device may use it.
    @Published private(set) var waitingForApproval = false
    /// For the history: when this connection started, and samples of how it went.
    private var connectedAt: Date?
    private var fpsTotal = 0.0, fpsSamples = 0, latencyTotal = 0.0, latencySamples = 0
    @Published var route = ""
    @Published var path = ""
    @Published var latencyMs: Int?
    @Published var fps = 0
    /// Connected, but the shell has printed nothing: the Mac may be showing a permission question.
    @Published private(set) var terminalQuiet = false
    private var sawOutput = false
    /// Set once the user picks a mode; nil follows the space available.
    @Published var chosenPointerMode: PointerMode?
    @Published var showHUD = true
    @Published private(set) var quality = QualityLevel.high
    @Published private(set) var suggestion: QualityLevel?
    /// False on Macs whose Porthole can't change quality.
    @Published private(set) var canChangeQuality = false
    /// False when trying again can't help.
    @Published private(set) var canRetry = true
    /// The connection dropped and this is trying again by itself.
    @Published private(set) var reconnecting = false
    private var reconnectTries = 0
    /// How long to wait before each try after a drop. After the last one it asks.
    static let reconnectDelays: [Double] = [0.5, 1, 2, 4, 8]
    private var advisor = QualityAdvisor()
    static let suggestKey = "suggestQuality"
    /// The quality to start with on cellular data or a hotspot. Missing or "high": the same as Wi-Fi.
    static let cellularKey = "cellularQuality"

    /// Gets the Mac's key once it proves one, so a reconnect checks it too.
    private(set) var host: PairedHost
    let kind: SessionKind
    /// The terminal view. Output waits here until it is set.
    var onTerminal: ((TerminalEvent) -> Void)? {
        didSet {
            guard let onTerminal else { return }
            waiting.forEach(onTerminal)
            waiting.removeAll()
        }
    }
    /// The Mac says the last click landed in something to type in, or didn't.
    @Published private(set) var typing: (on: Bool, count: Int) = (false, 0)
    private var waiting: [TerminalEvent] = []
    private var lastPong = Date()
    private var terminalSize = TerminalSize(cols: 80, rows: 24)
    let renderer = VideoRenderer()
    let extras = SessionExtras()
    /// This session's call, when the Mac takes calls. Ends with the session.
    @Published private(set) var call: CallModel?
    /// Whether this device says it has Premium in its invites (the iPhone and iPad).
    var premium: () -> Bool? = { nil }
    /// Whether a call from this Mac is answered without a tap now (Premium, the switch, the app in front).
    var autoAnswer: () -> Bool = { false }
    private var session: OpenedSession?
    private var tasks: [Task<Void, Never>] = []

    /// The Mac keeps this device's shell when it disconnects.
    private(set) var shellStays = false

    // Logging in with a saved password.
    @Published private(set) var macLocked = false
    @Published private(set) var unlocking = false
    @Published private(set) var unlockMessage: String?
    @Published private(set) var canUnlock = false
    private var lockNonce: Data?
    private var unlockSent = false
    /// Only for a Mac found locked when connecting, never one you lock during the session.
    private var autoLogIn = false

    /// What the Mac said it is, the key it proved if it answered as this Mac, the ID it gave, and the way in.
    private let onConnected: (DeviceInfo?, Data?, String, ConnectionMode) -> Void
    /// What the computer runs: what it said when it answered, else what it said last time. A host saved before
    /// it said anything is a Mac (only Macs were hosts then).
    @Published private(set) var platform: DeviceInfo.Platform = .mac
    /// The Mac said whether it can open terminals.
    private let onHostsTerminal: (Bool) -> Void
    /// The Mac's person removed this device.
    private let onRemoved: () -> Void

    init(host: PairedHost, kind: SessionKind = .screen, onConnected: @escaping (DeviceInfo?, Data?, String, ConnectionMode) -> Void = { _, _, _, _ in },
         onHostsTerminal: @escaping (Bool) -> Void = { _ in }, onRemoved: @escaping () -> Void = {}) {
        self.onRemoved = onRemoved
        self.host = host
        self.kind = kind
        self.onConnected = onConnected
        self.onHostsTerminal = onHostsTerminal
        platform = host.device?.platform ?? .mac
    }

    func start() { start(retrying: false) }

    private func start(retrying: Bool) {
        NetworkCost.start()
        stop()
        if !retrying { (reconnecting, reconnectTries) = (false, 0) }
        latencyMs = nil
        suggestion = nil
        canChangeQuality = false
        canRetry = true
        (macLocked, unlocking, unlockMessage, canUnlock) = (false, false, nil, false)
        (lockNonce, unlockSent, autoLogIn) = (nil, false, false)
        state = .connecting
        tasks.append(Task {
            do {
                #if os(iOS)
                let s = host.id == DemoMac.id ? DemoMac.open(kind)
                    : try await Connector.connect(host, kind: kind, size: terminalSize, onWaiting: { [weak self] in self?.waitingForApproval = true })
                #else
                let s = try await Connector.connect(host, kind: kind, size: terminalSize, onWaiting: { [weak self] in self?.waitingForApproval = true })
                #endif
                waitingForApproval = false
                if Task.isCancelled {
                    s.channel.close()
                    if let c = s.tailcatClient { await TailcatClients.shared.release(c) }
                    return
                }
                session = s
                (reconnecting, reconnectTries) = (false, 0)
                if let d = s.authOK.device?.checked { platform = d.platform }
                route = s.route
                connectedAt = Date()
                (fpsTotal, fpsSamples, latencyTotal, latencySamples) = (0, 0, 0, 0)
                shellStays = s.authOK.via == .tailcat
                state = .connected
                if kind == .terminal { watchForOutput() }
                if kind == .screen { extras.begin(s.channel, s.authOK) }
                if s.authOK.acceptsCalls == true, kind != .approve {
                    let c = CallModel(link: CallLink(channel: s.channel, peerAccepts: true), peerName: host.name)
                    c.premium = premium
                    c.autoAnswer = autoAnswer
                    call = c
                }
                canChangeQuality = kind == .screen && s.authOK.acceptsQuality == true
                // The answer must come from the Mac the password was saved for.
                canUnlock = kind == .screen && s.authOK.acceptsUnlock == true && s.authOK.hostID == host.id
                advisor.restart(LockPolicy.now())
                // Settings › Sessions › On cellular data. Only for a new session's first quality.
                if canChangeQuality, quality == .high, NetworkCost.expensive,
                   let q = QualityLevel(rawValue: UserDefaults.standard.string(forKey: Self.cellularKey) ?? "") { quality = q }
                if canChangeQuality, quality != .high { s.channel.send(.quality, json: QualityRequest(level: quality)) }
                let proven = s.authOK.hostID == host.id ? s.hostKey : nil
                if host.hostKey == nil, let proven { host.hostKey = proven }
                onConnected(s.authOK.device?.checked, proven, s.authOK.hostID, s.mode)
                if let hosts = s.authOK.hostsTerminal { onHostsTerminal(hosts) }
                #if os(iOS)
                if s.authOK.via == .tailcat, host.id != DemoMac.id {
                    let host = host
                    Task { await AccessReminder.reschedule(for: host, autoRevokeDays: s.authOK.autoRevokeDays) }
                }
                #endif
                if kind == .terminal {
                    emit(.reset)
                    s.channel.send(.terminalResize, json: terminalSize)   // it may have changed while connecting
                }
                run(s)
                deliverUnlockKey()
                #if os(iOS)
                if s.authOK.acceptsPush == true, let g = await PushModel.shared.grant(hostID: host.id) {
                    s.channel.send(.pushGrant, json: g)
                }
                #endif
            } catch {
                guard !Task.isCancelled else { return }
                waitingForApproval = false
                if case ConnectorError.removed = error {
                    canRetry = false
                    onRemoved()
                }
                if case ConnectorError.noTerminal = error {
                    canRetry = false
                    onHostsTerminal(false)
                }
                // While trying again after a drop, a Mac that can't be reached yet gets another try. One that answers
                // and says no doesn't.
                if reconnecting, canRetry, !Self.isRefusal(error) { return dropped(Self.describe(error)) }
                (reconnecting, reconnectTries) = (false, 0)
                state = .ended(Self.describe(error))
            }
        })
    }

    /// The connection dropped without the Mac saying why: try again by itself a few times, then ask.
    private func dropped(_ reason: String) {
        stop()
        guard canRetry, reconnectTries < Self.reconnectDelays.count else {
            (reconnecting, reconnectTries) = (false, 0)
            state = .ended(reason)
            return
        }
        let wait = Self.reconnectDelays[reconnectTries]
        reconnectTries += 1
        reconnecting = true
        state = .connecting
        tasks.append(Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, self.reconnecting else { return }
            self.start(retrying: true)
        })
    }

    /// The Mac answered and said no (as opposed to not being reachable).
    static func isRefusal(_ error: Error) -> Bool {
        if let c = error as? ConnectorError {
            if case .noRoute = c { return false }       // Tailscale may be coming back too
            return true
        }
        if let w = error as? WireError, case .unexpected(let text) = w, text.hasPrefix("refused: ") { return true }
        return false
    }

    func stop() {
        recordHistory()
        if kind == .screen { send(.releaseAll) }
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        extras.end()
        call?.close()
        call = nil
        if let s = session {
            s.channel.close()
            if let client = s.tailcatClient { Task { await TailcatClients.shared.release(client) } }
        }
        session = nil
    }

    /// Once per connection, when it ends.
    private func recordHistory() {
        guard let start = connectedAt else { return }
        connectedAt = nil
        #if os(iOS)
        if host.id == DemoMac.id { return }
        #endif
        ConnectionHistory.add(ConnectionEntry(hostID: host.id, startedAt: start, seconds: Int(Date().timeIntervalSince(start).rounded()),
                                              route: route, kind: kind.rawValue,
                                              averageFPS: kind == .screen && fpsSamples > 0 ? fpsTotal / Double(fpsSamples) : nil,
                                              averageLatencyMs: latencySamples > 0 ? latencyTotal / Double(latencySamples) : nil))
    }

    func send(_ event: InputEvent) {
        session?.channel.sendInput(event)
    }

    /// The computer can leave its own pointer out of the picture while this device draws it.
    var canHidePointer: Bool { state == .connected && session?.authOK.acceptsPointer == true }

    func showPointerInPicture(_ shown: Bool) {
        guard canHidePointer else { return }
        session?.channel.send(.pointer, json: PointerRequest(shown: shown))
    }

    /// The last round trip in ms, or how long the computer has been silent if that is worse. Nil until the first answer.
    var lagNow: Int? {
        guard state == .connected, let latencyMs else { return nil }
        // A late answer is a slow one, even before it arrives.
        return max(latencyMs, Int(Date().timeIntervalSince(lastPong) * 1000) - 1000)
    }

    /// Mission Control on a Mac, the Start menu on a PC, and the like.
    func send(_ shortcut: SystemShortcut) {
        shortcut.events.forEach(send)
    }

    // MARK: Saved password

    /// A password is saved, not yet tried in this session, and the Mac has its key.
    var canLogIn: Bool {
        canUnlock && macLocked && !unlocking && !unlockSent && lockNonce != nil
            && UnlockStore.isSaved(host.id) && !UnlockStore.isPaused(host.id) && UnlockStore.pendingKey(host.id) == nil
    }

    func passwordSaved() {
        unlockMessage = nil
        objectWillChange.send()
        guard canUnlock else { return }
        autoLogIn = macLocked && !unlockSent
        if macLocked, unlockSent { unlockMessage = String(localized: "Saved. It's used the next time you connect.") }
        deliverUnlockKey()
    }

    private func deliverUnlockKey() {
        guard canUnlock, let key = UnlockStore.pendingKey(host.id) else { return }
        session?.channel.send(.unlockKey, json: key)
    }

    fileprivate func gotLockState(_ s: LockState) {
        guard canUnlock, s.nonce.count == 32 else { return }
        if lockNonce == nil { autoLogIn = s.locked }
        lockNonce = s.nonce
        if macLocked != s.locked {
            macLocked = s.locked
            if !s.locked { unlockMessage = nil; autoLogIn = false }
        }
        logInIfWanted()
    }

    fileprivate func gotUnlockReady(_ r: UnlockReady) {
        UnlockStore.keyDelivered(host.id, id: r.id)
        objectWillChange.send()
        logInIfWanted()
    }

    private func logInIfWanted() {
        guard autoLogIn, canLogIn else { return }
        autoLogIn = false
        logIn()
    }

    func logIn() {
        guard canLogIn, let nonce = lockNonce, let channel = session?.channel else { return }
        unlocking = true
        unlockMessage = nil
        Task {
            do {
                let r = try await AppLock.shared.whileAsking { try await UnlockStore.sealed(for: host.id, name: host.name, nonce: nonce) }
                // Still the same connection, and still locked.
                guard state == .connected, session?.channel === channel, macLocked, !unlockSent else { unlocking = false; return }
                unlockSent = true
                channel.send(.unlock, json: r)
                try? await Task.sleep(for: .seconds(20))
                if session?.channel === channel, unlocking { unlocking = false; unlockMessage = String(localized: "The computer didn't answer. Type the password instead.") }
            } catch {
                unlocking = false
                switch error as? UnlockStore.Problem {
                case .cancelled: break
                case .gone:
                    UnlockStore.remove(host.id)
                    unlockMessage = String(localized: "The saved password is gone, because \(AppLock.methodName) changed on this device. Save it again.")
                default: unlockMessage = String(localized: "Couldn't read the saved password.")
                }
            }
        }
    }

    fileprivate func gotUnlockResult(_ r: UnlockResult) {
        guard unlockSent, unlocking else { return }
        unlocking = false
        switch r.outcome {
        case .unlocked, .notLocked: unlockMessage = nil
        case .wrongPassword:
            UnlockStore.pause(host.id)
            unlockMessage = String(localized: "The saved password didn't work.")
        case .unknownKey:
            UnlockStore.pause(host.id)
            unlockMessage = String(localized: "The computer no longer accepts the saved password. Save it again.")
        case .cantType:
            UnlockStore.pause(host.id)
            unlockMessage = String(localized: "The computer's keyboard layout can't type the saved password.")
        case .refused: unlockMessage = String(localized: "Couldn't log in. Type the password instead.")
        }
    }

    private func watchForOutput() {
        sawOutput = false
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !self.sawOutput, self.state == .connected else { return }
            self.terminalQuiet = true
        }
    }

    func type(_ data: Data) {
        session?.channel.send(.terminalData, data)
    }

    func resize(cols: Int, rows: Int) {
        let size = TerminalSize(cols: cols, rows: rows)
        guard size != terminalSize else { return }
        terminalSize = size
        session?.channel.send(.terminalResize, json: size)
    }

    func setQuality(_ level: QualityLevel) {
        guard canChangeQuality, level != quality else { return }
        advisor.changed(from: quality, to: level, now: LockPolicy.now())
        quality = level
        suggestion = nil
        session?.channel.send(.quality, json: QualityRequest(level: level))
    }

    func dismissSuggestion() {
        advisor.dismissed(level: quality, now: LockPolicy.now())
        suggestion = nil
    }

    private func watchQuality() {
        guard canChangeQuality, let ms = lagNow else { return }
        advisor.add(ms, level: quality, now: LockPolicy.now())
        let wanted = UserDefaults.standard.object(forKey: Self.suggestKey) as? Bool ?? true
        let next = wanted ? advisor.suggestion : nil
        if suggestion != next { suggestion = next }
    }

    private func emit(_ event: TerminalEvent) {
        if case .reset = event {} else { sawOutput = true; terminalQuiet = false }
        if let onTerminal { onTerminal(event) } else { waiting.append(event) }
    }

    // MARK: Loops

    private func run(_ s: OpenedSession) {
        let channel = s.channel
        let renderer = self.renderer
        let extras = self.extras
        let files = extras.files, player = extras.player
        let callLink = call?.link
        renderer.onNeedKeyframe = { channel.send(.requestKeyframe) }
        let heard = Heard()

        // Reader (off the main actor): video + pongs.
        tasks.append(Task.detached { [weak self] in
            do {
                while !Task.isCancelled {
                    let frame = try await channel.nextFrame()
                    heard.now()
                    switch frame.type {
                    case .videoFrame:
                        if let f = try? VideoFrame(decoding: frame.payload) { renderer.enqueue(f) }
                    case .videoFormat:
                        if let f = try? VideoFormat(decoding: frame.payload) { renderer.setFormat(f) }
                    case .audioPacket:
                        player.play(frame.payload)
                    case .audioFormat:
                        if let f = try? AudioFormat(decoding: frame.payload) {
                            await MainActor.run { if !Task.isCancelled, extras.soundOn { player.start(f) } }
                        }
                    case .fileOffer, .fileAnswer, .fileAck, .fileData:
                        files.current?.handle(frame)
                    case .clipboard:
                        if let c = try? ClipboardContent(decoding: frame.payload) { await MainActor.run { if !Task.isCancelled { extras.got(c) } } }
                    case .displays:
                        if let d = try? frame.decodeJSON(DisplayList.self) { await MainActor.run { if !Task.isCancelled { extras.got(d) } } }
                    case .terminalData:
                        await MainActor.run { self?.emit(.output(frame.payload)) }
                    case .terminalReplay:
                        await MainActor.run { self?.emit(.replay(frame.payload)) }
                    case .terminalExit:
                        await MainActor.run { self?.state = .ended(String(localized: "The shell ended.")) }
                        return
                    case .textFocus:
                        if let t = try? frame.decodeJSON(TextFocusState.self) {
                            await MainActor.run { if let self { self.typing = (t.typing, self.typing.count + 1) } }
                        }
                    case .lockState:
                        if let s = try? frame.decodeJSON(LockState.self) { await MainActor.run { if !Task.isCancelled { self?.gotLockState(s) } } }
                    case .unlockReady:
                        if let r = try? frame.decodeJSON(UnlockReady.self) { await MainActor.run { if !Task.isCancelled { self?.gotUnlockReady(r) } } }
                    case .unlockResult:
                        if let r = try? frame.decodeJSON(UnlockResult.self) { await MainActor.run { if !Task.isCancelled { self?.gotUnlockResult(r) } } }
                    case .pong:
                        if let p = try? frame.decodeJSON(Ping.self) {
                            let ms = Int((Ping.nowMicros() &- p.t) / 1000)
                            await MainActor.run {
                                self?.latencyMs = ms; self?.lastPong = Date()
                                if ms >= 0, ms < 10_000 { self?.latencyTotal += Double(ms); self?.latencySamples += 1 }
                            }
                        }
                    case .ping:
                        channel.pong(frame)
                    case .refused:
                        let reason = (try? frame.decodeJSON(Refused.self).reason) ?? String(localized: "Refused")
                        await MainActor.run { self?.state = .ended(reason) }
                        return
                    default:
                        callLink?.handle(frame)
                    }
                }
            } catch {
                await MainActor.run {
                    // A cancelled reader belongs to an earlier connection.
                    // The Mac closing the connection cleanly means it, or its person, ended it (another device took
                    // over, Disconnect on the Mac): ask. Anything else is the network, so try again by itself.
                    guard !Task.isCancelled, let self, self.state == .connected else { return }
                    if case WireError.closed = error { self.state = .ended(String(localized: "Disconnected")) }
                    else { self.dropped(String(localized: "Disconnected")) }
                }
            }
        })

        // Ping every second; fps counter. A Mac that stops answering is gone.
        lastPong = Date()
        tasks.append(Task { [weak self] in
            var tick = Date()
            while !Task.isCancelled {
                channel.send(.ping, json: Ping(t: Ping.nowMicros()))
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                // This loop runs on the main thread. When that was held up (macOS can stall it, for example while
                // fetching a Universal Clipboard item), no pings went out, so the silence is ours, not the Mac's.
                if Date().timeIntervalSince(tick) > 3 { heard.now() }
                tick = Date()
                if heard.seconds > 10, self.state == .connected {
                    self.dropped(String(localized: "The connection was lost."))
                    return
                }
                self.fps = renderer.takeFrameCount()
                if let call = self.call, call.isLive { call.media.yield(screenCutting: false) }
                if self.fps > 0 { self.fpsTotal += Double(self.fps); self.fpsSamples += 1 }
                self.watchQuality()
            }
        })

        // Tailcat path: direct (peer-to-peer) or relayed via DERP.
        if let client = s.tailcatClient {
            tasks.append(Task { [weak self] in
                while !Task.isCancelled {
                    if let info = try? await client.path() {
                        let text = info.isDirect ? "peer-to-peer" : "relay \(info.relayRegionCode ?? "?")"
                        self?.path = text
                    }
                    try? await Task.sleep(for: .seconds(5))
                }
            })
        } else if host.usesTailscale {
            path = "tailnet"
        }
    }

    static func describe(_ error: Error) -> String {
        if let w = error as? WireError, case .unexpected(let text) = w {
            return text.hasPrefix("refused: ") ? String(text.dropFirst(9)) : text
        }
        return (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}

/// When anything last came from the Mac. Set by the reader, which never waits for the main thread.
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    func now() { lock.withLock { last = Date() } }
    var seconds: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
}
