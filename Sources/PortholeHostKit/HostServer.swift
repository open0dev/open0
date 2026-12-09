// SPDX-License-Identifier: Apache-2.0
// The Mac host engine: listeners, access rules, pairing, revocation, sessions.
//
// Access rules
//  • Tailscale: the tailnet ACL is the gate. Any peer the ACL lets reach this
//    port may connect; no pairing. We bind only to the tailnet IP, reject
//    non-tailnet peers, and look up who they are (WhoIs) to show and log it.
//    Optional: only this Mac's own Tailscale user (`onlyMyTailnetUser`).
//  • Tailcat: scan a QR/link once. The device's WireGuard key joins the Tailcat
//    allowlist and it gets a secret for the HMAC challenge. It stays trusted
//    while it's used; after `autoRevokeDays` without use it is revoked.
//    Revoking = delete the record + restart the Tailcat listener (same key and
//    region, so the address is unchanged) to drop it from the allowlist.

import CoreGraphics
import Foundation
import Network
import PortholeCore
import TailcatKit

public enum HostEvent: Sendable {
    case stateChanged
    case pairingOpened(PairingInfo)
    case pairingClosed
    /// Answer with `answerPairing`.
    case pairingRequested(HostServer.PairingRequest)
    case paired(String)
    /// The person allowed a device on the tailnet.
    case allowed(String)
    case revoked(name: String, reason: String)
    case sessionStarted(SessionInfo)
    case sessionEnded(SessionInfo)
    case refused(String)
    case error(String)
    /// An AI app asks for a scope. Answer with `answerAI`.
    case aiRequested(AIRequest)
    case aiStarted(AIStatus)
    case aiEnded(AIStatus)
    /// Something an AI app did, or was refused, in words for the log. Never typed text or clipboard contents.
    case aiAction(name: String, what: String)
    /// An AI app asks the person a yes/no question. Answer with `answerAIQuestion`.
    case aiAsked(AIQuestion)
    /// A device the person chose answered a question the Mac was waiting on.
    case approvalAnswered(ApprovalRequest, by: String, allow: Bool)
    /// A question (by `ApprovalRequest.id`) isn't waiting any more, wherever it was answered. Close its panel.
    case approvalClosed(String)
    /// A call in the current session (docs/VIDEO-CALL.md). The app rings, and runs the camera and microphone.
    case call(CallLink.Event, SessionInfo)
    /// The Mac answered a call by itself (the device's auto-answer switch).
    case callAutoAnswered(SessionInfo, video: Bool)
}

public struct PairingInfo: Sendable, Equatable {
    public enum Kind: Sendable { case tailcat, tailscale }
    public var kind: Kind
    public var url: String
    /// Tailcat pairing links expire; Tailscale links contain no secret and don't.
    public var expires: Date?
}

public struct HostSnapshot: Sendable {
    public var hostName: String
    public var settings: HostSettings
    public var tailscale: TailscaleStatus
    public var tailscaleActive: Bool
    public var tailscaleEndpoint: String?
    public var tailcatActive: Bool
    public var devices: [PairedDevice]
    public var session: SessionInfo?
    public var pairing: PairingInfo?
    public var running: Bool
    /// Devices that saved this Mac's password.
    public var savedLogins: [String] = []
    /// The AI app connected through the local socket, if any.
    public var ai: AIStatus?
    /// An AI app waiting for the person's answer.
    public var aiRequest: AIRequest?
    /// An AI app's yes/no question waiting for an answer.
    public var aiQuestion: AIQuestion?
    /// Devices that may answer questions and are connected now, by paired device ID or tailnet key.
    public var listening: Set<String> = []
    /// Apps the person chose "Always Allow" for.
    public var aiApps: [AIApp] = []
    /// The AI socket exists (Settings › AI is on and the host is running).
    public var aiListening = false
    /// Devices allowed over Tailscale.
    public var tailnetDevices: [TailnetDevice] = []
    /// Finished sessions, newest first.
    public var history: [ConnectionRecord] = []
}

public final class HostServer: @unchecked Sendable {
    public var onEvent: (@Sendable (HostEvent) -> Void)?
    /// The Mac's own name, from System Settings › General › Sharing.
    public let systemName: String
    /// What devices see: Settings › General's name, or the Mac's own.
    public var hostName: String {
        let chosen = settings.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return chosen.isEmpty ? systemName : String(chosen.prefix(63))
    }

    private let store: HostStore
    private let audit: AuditLog
    /// The on-this-Mac record of connections, pairings and refusals.
    public var auditLogURL: URL { audit.url }
    private let push: PushSender
    private let keepAwake = KeepAwake()
    private let lock = NSLock()
    private var tailscale = TailscaleStatus.unknown
    private var useTailscale = false
    private var useTailcat = false
    private var running = false
    private var tailcatServer: TailcatServer?
    private var tailcatAddress: TailcatAddress?
    /// Removed devices' keys on the running Tailcat allowlist.
    private var removedKeysAllowed: Set<String> = []
    private var restartingTailcat = false
    private var nwListener: NWListener?
    private var pairing: PairingWindow?
    private var activeSession: Session?

    /// Set by the Mac app before `start()`: a person is here to answer calls. The CLI leaves it off, so it never
    /// says `acceptsCalls`.
    public var hostsCalls = false {
        // Auto-answer needs to know someone is at the Mac.
        didSet { if hostsCalls { Presence.shared.start() } }
    }
    /// Once a second while a screen session streams: whether the screen is cutting its bitrate (the camera yields).
    public var onScreenSecond: (@Sendable (_ cutting: Bool) -> Void)?

    /// The current session's call, if it can have one.
    public var currentCall: CallLink? { lock.withLock { activeSession?.call } }

    /// The person at the Mac calls the device. False when it can't take calls or a call is already open.
    @discardableResult
    public func startCall(video: Bool) -> Bool { currentCall?.invite(video: video) ?? false }

    /// The person at the Mac answers a ringing call.
    public func answerCall(accept: Bool, video: Bool) { currentCall?.answer(accept: accept, video: video) }

    public func endCall() { currentCall?.end() }

    /// The Mac's camera is sending this much: it comes off the screen's ceiling. 0 when it stops.
    public func setCallBudget(_ bits: Int) {
        lock.withLock { activeSession }?.setCallBudget(bits)
    }

    private func callEvent(_ event: CallLink.Event, link: CallLink, info: SessionInfo) {
        guard case .ringing(let invite) = event else { return emit(.call(event, info)) }
        let (on, camera, identified) = autoAnswerSwitch(info)
        let decision = CallPolicy.decide(switchOn: on, camera: camera, peerPremium: invite.premium == true,
                                         identified: identified, locked: LockScreen.isLocked,
                                         lastLocalInput: Presence.shared.lastLocalInput)
        switch decision {
        case .unavailable:
            // Nobody is there to answer, and a locked Mac never turns its camera on.
            link.answer(accept: false, reason: .unavailable)
            emit(.call(.declined(.unavailable), info))
        case .answer(let camera) where CallPolicy.permissionsGranted(camera: camera):
            // Said before the call starts, so the app and the audit log show it was automatic.
            emit(.callAutoAnswered(info, video: camera))
            link.answer(accept: true, video: camera)
        case .answer, .ring:
            // An automatic answer never asks for a permission: without it, the call rings.
            emit(.call(event, info))
        }
    }

    /// The device's "Answer calls automatically" switch, and whether Open0 knows for sure which device is calling.
    private func autoAnswerSwitch(_ info: SessionInfo) -> (on: Bool, camera: Bool, identified: Bool) {
        let state = store.snapshot
        if let id = info.deviceID, let d = state.devices.first(where: { $0.id == id }) {
            return (d.autoAnswer == true, d.autoAnswerCamera == true, true)
        }
        if let key = info.tailnetKey, let d = state.tailnetDevices.first(where: { $0.id == key }) {
            // The install ID is only what the device says; the login whois sees is what proves it.
            return (d.autoAnswer == true, d.autoAnswerCamera == true, d.autoAnswers(whoisLogin: info.tailnetLogin))
        }
        return (false, false, false)
    }

    /// "Answer calls automatically" for a paired device's ID or a tailnet device's key. Off by default. A tailnet
    /// device known only by its name can't have it.
    public func setAutoAnswer(_ on: Bool, camera: Bool, key: String) {
        store.update { state in
            if let i = state.devices.firstIndex(where: { $0.id == key }) {
                state.devices[i].autoAnswer = on ? true : nil
                state.devices[i].autoAnswerCamera = on && camera ? true : nil
            }
            if let i = state.tailnetDevices.firstIndex(where: { $0.id == key }) {
                let ok = on && state.tailnetDevices[i].canAutoAnswer
                state.tailnetDevices[i].autoAnswer = ok ? true : nil
                state.tailnetDevices[i].autoAnswerCamera = ok && camera ? true : nil
            }
        }
        emit(.stateChanged)
    }
    private var sweepTask: Task<Void, Never>?
    /// Open shells by device. They outlive a connection; see TerminalShell.
    private var shells: [String: TerminalShell] = [:]
    /// Connections that haven't proved who they are.
    private var unknownPeers = 0
    static let maxUnknownPeers = 16

    /// Asks the person at this Mac about a device that has the pairing code.
    public struct PairingRequest: Sendable, Equatable { public let id: UUID; public let name: String; public let code: String }
    private var awaiting: (request: PairingRequest, answer: CheckedContinuation<Bool, Never>)?
    /// AI apps on this Mac, over a local socket. See docs/AI-CONNECTOR.md.
    private var ai: AIHost!
    /// Questions the Mac waits on, also sent to the devices the person chose (`approve` sessions).
    private let approvals = ApprovalHub()
    private var lastAttention = Date.distantPast
    /// At most one `attention` push a minute.
    static let attentionInterval: TimeInterval = 60

    private struct PairingWindow {
        let id = UUID()
        let token: Data
        let expires: Date
        let server: TailcatServer
        let info: PairingInfo
    }

    public static let pairingLifetime: TimeInterval = 300

    public init() throws {
        store = try HostStore()
        audit = AuditLog(directory: store.url.deletingLastPathComponent())
        push = PushSender(store: store)
        systemName = Host.current().localizedName ?? "Mac"
        ai = AIHost(directory: store.url.deletingLastPathComponent(), store: store, approvals: approvals,
                    phoneInControl: { [weak self] in self?.phoneInControl ?? false },
                    emit: { [weak self] in self?.emit($0) })
        approvals.onOpened = { [weak self] _, listening in self?.callForAttention(except: listening) }
        approvals.onAnswered = { [weak self] r, by, allow in self?.emit(.approvalAnswered(r, by: by, allow: allow)) }
        approvals.onClosed = { [weak self] id in self?.emit(.approvalClosed(id)) }
    }

    public var hostID: String { store.snapshot.hostID }
    public var settings: HostSettings { store.snapshot.settings }

    public func snapshot() -> HostSnapshot {
        let state = store.snapshot
        let (aiStatus, aiRequest, aiQuestion, aiListening) = (ai.status, ai.request, ai.question, ai.isListening)
        let keys = approverKeys(state).filter(approvals.isListening)
        lock.lock(); defer { lock.unlock() }
        return HostSnapshot(hostName: hostName, settings: state.settings, tailscale: tailscale,
                            tailscaleActive: useTailscale, tailscaleEndpoint: endpointLocked,
                            tailcatActive: useTailcat && tailcatServer != nil, devices: state.devices,
                            session: activeSession?.info, pairing: pairing?.info, running: running,
                            savedLogins: state.unlockKeys.map(\.name), ai: aiStatus, aiRequest: aiRequest,
                            aiQuestion: aiQuestion, listening: keys, aiApps: state.aiApps, aiListening: aiListening,
                            tailnetDevices: state.tailnetDevices, history: state.history)
    }

    private var endpointLocked: String? {
        guard useTailscale, let ip = tailscale.ipv4 else { return nil }
        return "\(ip):\(store.snapshot.settings.port)"
    }

    private var tailscaleEndpoint: String? {
        lock.lock(); defer { lock.unlock() }
        return endpointLocked
    }

    private func emit(_ e: HostEvent) { audit.record(e); onEvent?(e) }

    // MARK: Lifecycle

    public func start() async throws {
        let ts = TailscaleDetector.detect()
        let settings = store.snapshot.settings
        let tsUp = ts.running && ts.ipv4 != nil
        var wantTailscale = false, wantTailcat = false
        switch settings.mode {
        case .auto: wantTailscale = tsUp; wantTailcat = !tsUp
        case .tailscale:
            guard tsUp else { throw WireError.unexpected("Tailscale isn't running on this Mac. \(ts.summary).") }
            wantTailscale = true
        case .tailcat: wantTailcat = true
        case .both: wantTailscale = tsUp; wantTailcat = true
        }
        lock.lock()
        tailscale = ts
        useTailscale = wantTailscale
        useTailcat = wantTailcat
        lock.unlock()

        keepAwake.apply(settings.keepAwake)
        if wantTailscale { try startTailscale(ip: ts.ipv4!, port: settings.port) }
        if wantTailcat { try await startTailcat() }

        lock.lock(); running = true; lock.unlock()
        syncAI()
        await sweepExpired()
        sweepTask?.cancel()
        sweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                await self?.sweepExpired()
            }
        }
        emit(.stateChanged)
    }

    public func stop() async {
        keepAwake.apply(.never)
        sweepTask?.cancel()
        await cancelPairing()
        lock.lock()
        let listener = nwListener, server = tailcatServer, session = activeSession
        nwListener = nil
        tailcatServer = nil
        tailcatAddress = nil
        restartingTailcat = true
        running = false
        lock.unlock()
        session?.stop()
        endShells { _ in true }
        ai.stop()
        listener?.cancel()
        await server?.close()
        lock.lock(); restartingTailcat = false; lock.unlock()
        emit(.stateChanged)
    }

    public func restart() async throws {
        await stop()
        try await start()
    }

    /// Saves settings; restarts listeners if the transport or port changed.
    public func updateSettings(_ new: HostSettings) async throws {
        let old = store.snapshot.settings
        guard new != old else { return }
        store.update { $0.settings = new }
        if new.onlyMyTailnetUser, !old.onlyMyTailnetUser {
            // Who is connected now was let in under the looser rule.
            lock.lock(); let s = activeSession; lock.unlock()
            if s?.info.via == .tailscale { s?.stop() }
            endShells { $0.hasPrefix("tailnet:") }
        }
        if !new.tailnetTerminal { endTerminal { $0.deviceID == nil } keys: { $0.hasPrefix("tailnet:") } }
        if old.ai.allowControl, !new.ai.allowControl { ai.controlTurnedOff() }
        if new.ai.enabled != old.ai.enabled { syncAI() }
        lock.lock(); let isRunning = running; lock.unlock()
        guard isRunning else { return }          // applied on start()
        keepAwake.apply(new.keepAwake)
        if new.mode != old.mode || new.port != old.port {
            try await restart()
        } else {
            if new.autoRevokeDays != old.autoRevokeDays { await sweepExpired() }
            emit(.stateChanged)
        }
    }

    // MARK: AI apps

    /// The socket exists exactly while Settings › AI is on and the host runs. Never in the App Store build.
    private func syncAI() {
        let want = store.snapshot.settings.ai.enabled && !Sandbox.active && lock.withLock({ running })
        if want {
            do { try ai.start() } catch { emit(.error("Open0 couldn't open its AI socket: \(error.localizedDescription)")) }
        } else {
            ai.stop()
        }
    }

    /// A device's screen session is on: it wins over an AI app.
    private var phoneInControl: Bool {
        lock.withLock { activeSession.map { $0.info.kind == .screen } ?? false }
    }

    /// The person's answer to an `aiRequested` event.
    public func answerAI(_ request: AIRequest, _ consent: AIConsent) { ai.answer(request, consent) }

    /// The person's answer to an `aiAsked` question. Nil: they dismissed it without answering.
    public func answerAIQuestion(_ question: AIQuestion, yes: Bool?) { ai.answer(question, yes) }

    // MARK: Devices that answer questions

    /// Lets a device answer this Mac's questions (`approve` sessions), or takes that back at once.
    /// `key` is a paired device's ID or a tailnet device's key.
    public func setAsks(_ on: Bool, key: String) {
        lock.lock(); let owner = tailscale.loginName; lock.unlock()
        store.update { state in
            if let i = state.devices.firstIndex(where: { $0.id == key }) { state.devices[i].asks = on ? true : nil }
            if let i = state.tailnetDevices.firstIndex(where: { $0.id == key }) {
                state.tailnetDevices[i].asks = on && state.tailnetDevices[i].canAsk(ownerLogin: owner) ? true : nil
            }
        }
        if !on { approvals.detach { $0 == key } }
        emit(.stateChanged)
    }

    private func approverKeys(_ state: HostState) -> Set<String> {
        Set(state.devices.filter { $0.asks == true }.map(\.id) + state.tailnetDevices.filter { $0.asks == true }.map(\.id))
    }

    /// "Open0 on one of your Macs needs you", to chosen devices that aren't connected. Never says which Mac or what.
    private func callForAttention(except listening: Set<String>) {
        let keys = approverKeys(store.snapshot).subtracting(listening)
        guard !keys.isEmpty else { return }
        let now = Date()
        let due = lock.withLock { () -> Bool in
            guard now.timeIntervalSince(lastAttention) >= Self.attentionInterval else { return false }
            lastAttention = now
            return true
        }
        if due { push.send(.attention, to: push.grants(for: keys)) }
    }

    /// The kill switch: ends the AI connection and lets go of every key and button.
    public func stopAI() { ai.stopActive() }

    /// Takes back "Always Allow" for an app.
    public func forgetAIApp(id: String) {
        ai.forget(appID: id)
        emit(.stateChanged)
    }

    /// Where AI apps connect: `open0-host mcp` relays stdio to it.
    public var aiSocketPath: String { ai.socketURL.path }

    /// Someone is connected or left a terminal running.
    public var isInUse: Bool {
        if ai.status != nil { return true }
        lock.lock(); defer { lock.unlock() }
        return activeSession != nil || shells.values.contains { $0.isRunning }
    }

    /// Tells phones that asked for notices that Porthole is back after a crash.
    public func announceRestart() { push.notifyAll(.restarted) }

    /// Passwords saved on devices stop working here until saved again.
    public func removeSavedLogins() {
        store.update { $0.unlockKeys.removeAll() }
        emit(.stateChanged)
    }

    public func disconnectSession() {
        lock.lock(); let s = activeSession; lock.unlock()
        s?.stop()
    }

    /// Lets a paired device open a terminal, or takes that back at once.
    public func setTerminalAllowed(_ on: Bool, deviceID: String) {
        store.update { state in
            if let i = state.devices.firstIndex(where: { $0.id == deviceID }) { state.devices[i].terminalAllowed = on }
        }
        if !on { endTerminal { $0.deviceID == deviceID } keys: { $0 == "device:\(deviceID)" } }
        emit(.stateChanged)
    }

    // MARK: Terminals

    private func endTerminal(session matches: (SessionInfo) -> Bool, keys: (String) -> Bool) {
        lock.lock(); let s = activeSession; lock.unlock()
        if let s, s.info.kind == .terminal, matches(s.info) { s.stop() }
        endShells(keys)
    }

    private func endShells(_ matching: (String) -> Bool) {
        lock.lock()
        let ended = shells.filter { matching($0.key) }
        ended.keys.forEach { shells[$0] = nil }
        lock.unlock()
        ended.values.forEach { $0.kill() }
    }

    /// The device's running shell, or a new one.
    private func shell(for key: String, size: TerminalSize) throws -> TerminalShell {
        lock.lock()
        if let s = shells[key], s.isRunning { lock.unlock(); return s }
        lock.unlock()
        let s = try TerminalShell(size: size)
        lock.lock()
        shells[key] = s
        lock.unlock()
        s.onExit = { [weak self, weak s] in
            guard let self, let s else { return }
            self.lock.withLock { if self.shells[key] === s { self.shells[key] = nil } }
        }
        return s
    }

    // MARK: Tailscale

    private func admitUnknownPeer() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard unknownPeers < Self.maxUnknownPeers else { return false }
        unknownPeers += 1
        return true
    }

    private func startTailscale(ip: String, port: UInt16) throws {
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWStream.tcpParameters()
        // Bind to the tailnet address only: never reachable from the LAN or internet.
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip), port: p)
        params.allowLocalEndpointReuse = true

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            // Programs on this Mac reach its tailnet address too, and no ACL covers them.
            guard let peerIP = TailscaleInterface.tailnetIP(conn.endpoint), !TailscaleInterface.isLocal(peerIP) else {
                hostLog("!! Rejected a peer that isn't another tailnet device")
                conn.cancel()
                return
            }
            Task {
                do {
                    let stream = try await NWStream.start(conn)
                    await self.handle(stream: stream, via: .tailscale, peerIP: peerIP, pairingOnly: false)
                } catch {
                    hostLog("!! Tailscale connection failed: \(error)")
                }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                hostLog("!! Tailscale listener failed: \(error)")
                self?.emit(.error("Tailscale listener failed: \(error.localizedDescription)"))
            }
        }
        listener.start(queue: DispatchQueue(label: "porthole.listener"))
        lock.lock(); nwListener = listener; lock.unlock()
    }

    // MARK: Tailcat

    private func startTailcat() async throws {
        var snap = store.snapshot
        let identity: Identity
        if let json = snap.tailcatIdentityJSON, let saved = try? Identity(json: json) {
            identity = saved
        } else {
            identity = try Identity.generate()
            store.update { $0.tailcatIdentityJSON = identity.json }
            snap = store.snapshot
        }
        if !PostQuantum.hasPresharedKey(identity) {
            hostLog("!! This Mac's Tailcat key has no pre-shared key: sessions lose their post-quantum layer")
        }
        let relay: RelaySelection = snap.tailcatRegionID.map { .region($0) } ?? .automatic
        // Tailcat lets everyone in when this list is empty, so it never is: the key of an
        // identity nobody keeps stands in.
        // Removed devices can still reach the listener, only to hear that they were removed.
        let removedKeys = snap.removedDevices.filter(\.current).compactMap { $0.tailcatPublicKey.flatMap(NodePublicKey.init(rawValue:)) }
        let allowed = [try Identity.generate().publicKey]
            + snap.devices.compactMap { $0.tailcatPublicKey.flatMap(NodePublicKey.init(rawValue:)) }
            + removedKeys

        let server = try TailcatServer(configuration: .init(identity: identity, relay: relay, allowedClients: allowed))
        let listener = try await server.listen(on: snap.settings.port)
        let address = try await server.start()

        // Pin the relay region so the address (which encodes it) never changes.
        if snap.tailcatRegionID == nil, let region = try? address.parse().regionID {
            store.update { $0.tailcatRegionID = region }
        }
        lock.lock()
        tailcatServer = server
        tailcatAddress = address
        removedKeysAllowed = Set(removedKeys.map(\.rawValue))
        lock.unlock()
        acceptLoop(listener, owner: server, pairingOnly: false)
    }

    /// Restart with the current allowlist (used after revoking). Same identity
    /// and region, so paired devices keep working without re-pairing.
    private func restartTailcat() async {
        lock.lock()
        guard useTailcat else { lock.unlock(); return }
        let old = tailcatServer
        tailcatServer = nil
        restartingTailcat = true
        lock.unlock()
        await old?.close()
        do {
            try await startTailcat()
        } catch {
            emit(.error("Tailcat restart failed: \(error.localizedDescription)"))
        }
        lock.lock(); restartingTailcat = false; lock.unlock()
        emit(.stateChanged)
    }

    private func acceptLoop(_ listener: Listener, owner: TailcatServer, pairingOnly: Bool) {
        Task {
            do {
                for try await conn in listener.connections {
                    let stream = TailcatStream(conn, owner: owner)
                    Task { await self.handle(stream: stream, via: .tailcat, peerIP: nil, pairingOnly: pairingOnly) }
                }
            } catch {
                lock.lock(); let expected = restartingTailcat || pairingOnly; lock.unlock()
                if !expected { hostLog("!! Tailcat listener ended: \(error)") }
            }
        }
    }

    // MARK: Pairing / adding devices

    /// Tailcat: opens a 5-minute, single-use pairing QR (a throwaway Tailcat
    /// address + one-time token). Tailscale-only: returns a plain "add this
    /// Mac" link with no secret (the ACL decides access).
    @discardableResult
    public func openPairing() async throws -> PairingInfo {
        await cancelPairing()
        let settings = store.snapshot.settings
        lock.lock(); let tailcat = useTailcat; lock.unlock()

        guard tailcat else {
            guard let ts = tailscaleEndpoint else { throw WireError.unexpected("Open0 isn't listening yet.") }
            let invite = PairingInvite(hostName: hostName, port: settings.port, token: nil,
                                       pairingTailcatAddress: nil, tailscaleEndpoint: ts)
            let info = PairingInfo(kind: .tailscale, url: invite.url.absoluteString, expires: nil)
            emit(.pairingOpened(info))
            return info
        }

        let token = SessionAuth.randomBytes(24)
        // Throwaway Tailcat server: anyone holding the QR can reach it, but it
        // only speaks the pairing protocol and is closed after use or 5 minutes.
        let ps = try TailcatServer()
        let l = try await ps.listen(on: settings.port)
        let address = try await ps.start()
        acceptLoop(l, owner: ps, pairingOnly: true)

        let invite = PairingInvite(hostName: hostName, port: settings.port, token: token,
                                   pairingTailcatAddress: address.rawValue, tailscaleEndpoint: tailscaleEndpoint)
        let expires = Date().addingTimeInterval(Self.pairingLifetime)
        let info = PairingInfo(kind: .tailcat, url: invite.url.absoluteString, expires: expires)
        let window = PairingWindow(token: token, expires: expires, server: ps, info: info)
        lock.lock(); pairing = window; lock.unlock()
        emit(.pairingOpened(info))

        let id = window.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.pairingLifetime))
            guard let self else { return }
            self.lock.lock(); let same = self.pairing?.id == id; self.lock.unlock()
            if same { await self.cancelPairing() }
        }
        return info
    }

    public func cancelPairing() async {
        lock.lock()
        let window = pairing
        pairing = nil
        let waiting = awaiting
        awaiting = nil
        lock.unlock()
        waiting?.answer.resume(returning: false)
        if let window {
            await window.server.close()
            emit(.pairingClosed)
        }
    }

    /// Takes the pairing window if `token` matches; tokens are single-use.
    private func consumePairing(token: Data?) -> PairingWindow? {
        guard let token else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let w = pairing, Date() < w.expires, SessionAuth.constantTimeEqual(token, w.token) else { return nil }
        pairing = nil
        return w
    }

    // MARK: Revocation

    public func revoke(deviceID: String, reason: String = "Revoked on this Mac") async {
        guard let device = store.device(id: deviceID) else { return }
        store.update {
            $0.devices.removeAll { $0.id == deviceID }; $0.unlockKeys.removeAll { $0.deviceID == deviceID }
            $0.removedDevices = $0.removedDevices.filter(\.current)
                + [RemovedDevice(deviceID: deviceID, tailcatPublicKey: device.tailcatPublicKey, removedAt: Date())]
        }
        push.send(.removed, to: push.take(deviceIDs: [deviceID]))
        lock.lock(); let s = activeSession; lock.unlock()
        if s?.info.deviceID == deviceID { s?.stop() }
        endShells { $0 == "device:\(deviceID)" }
        approvals.detach { $0 == deviceID }
        emit(.revoked(name: device.name, reason: reason))
        await restartTailcat()
    }

    /// Removes a device allowed over Tailscale. Its next connection hears that it was removed, then it is a stranger again.
    public func removeTailnetDevice(id: String) {
        guard let device = store.snapshot.tailnetDevices.first(where: { $0.id == id }) else { return }
        store.update {
            $0.tailnetDevices.removeAll { $0.id == id }
            $0.removedDevices = $0.removedDevices.filter(\.current)
                + (InstallID.isValid(id) ? [RemovedDevice(installID: id, login: device.login, removedAt: Date())] : [])
        }
        lock.lock(); let s = activeSession; lock.unlock()
        if s?.info.tailnetKey == id { s?.stop() }
        approvals.detach { $0 == id }
        emit(.revoked(name: device.name, reason: "Revoked on this Mac"))
        emit(.stateChanged)
    }

    public func clearHistory() {
        store.update { $0.history.removeAll() }
        emit(.stateChanged)
    }

    /// Revokes Tailcat devices unused for longer than `autoRevokeDays`.
    func sweepExpired() async {
        lock.lock(); let stale = Set(shells.filter { $0.value.isStale }.keys); lock.unlock()
        if !stale.isEmpty { endShells { stale.contains($0) } }
        await dropToldKeys()
        let snap = store.snapshot
        let days = snap.settings.autoRevokeDays
        guard days > 0 else { return }
        let now = Date()
        lock.lock(); let inUse = activeSession?.info.deviceID; lock.unlock()
        let expired = snap.devices.filter { d in
            d.id != inUse && (d.expiry(autoRevokeDays: days).map { $0 < now } ?? false)
        }
        guard !expired.isEmpty else { return }
        let ids = Set(expired.map(\.id))
        store.update {
            $0.devices.removeAll { ids.contains($0.id) }; $0.unlockKeys.removeAll { k in k.deviceID.map(ids.contains) ?? false }
            $0.removedDevices = $0.removedDevices.filter(\.current)
                + expired.map { RemovedDevice(deviceID: $0.id, tailcatPublicKey: $0.tailcatPublicKey, removedAt: now) }
        }
        push.send(.removed, to: push.take(deviceIDs: ids))
        endShells { key in ids.contains { key == "device:\($0)" } }
        approvals.detach { ids.contains($0) }
        for d in expired {
            hostLog("Revoked \(d.name): unused for \(days) days")
            emit(.revoked(name: d.name, reason: "Not used for \(days) days"))
        }
        await restartTailcat()
    }

    /// Forgets removals that are no longer told, and takes their keys off the Tailcat allowlist once no session
    /// would be dropped by the restart.
    private func dropToldKeys() async {
        if store.snapshot.removedDevices.contains(where: { !$0.current }) {
            store.update { $0.removedDevices.removeAll { !$0.current } }
        }
        let keep = Set(store.snapshot.removedDevices.compactMap(\.tailcatPublicKey))
        let restart = lock.withLock { !removedKeysAllowed.isSubset(of: keep) && activeSession == nil }
        if restart { await restartTailcat() }
    }

    private func terminalStillAllowed(_ info: SessionInfo) -> Bool {
        guard let id = info.deviceID else { return store.snapshot.settings.tailnetTerminal }
        return store.device(id: id)?.terminalAllowed == true
    }

    private func touch(deviceID: String?, info: DeviceInfo? = nil) {
        guard let deviceID else { return }
        store.update { state in
            if let i = state.devices.firstIndex(where: { $0.id == deviceID }) {
                state.devices[i].lastUsed = Date()
                if let info { state.devices[i].info = info }
            }
        }
    }

    // MARK: Connections

    private func handle(stream: ByteStream, via: ConnectionMode, peerIP: String?, pairingOnly: Bool) async {
        let channel = MessageChannel(stream, maxFrame: Wire.maxUnknownPeerFrame)
        guard admitUnknownPeer() else { channel.close(); return }
        let known = OnceFlag()
        let admitted: () -> Void = { [weak self] in
            guard known.claim(), let self else { return }
            self.lock.withLock { self.unknownPeers -= 1 }
        }
        defer { admitted() }
        do {
            let first = try await withTimeout(.seconds(15)) { try await channel.nextFrame() }
            switch first.type {
            case .pairRequest where pairingOnly:
                try await handlePair(channel, try first.decodeJSON(PairRequest.self))
            case .hello where !pairingOnly:
                try await handleHello(channel, try first.decodeJSON(Hello.self), via: via, peerIP: peerIP, admitted: admitted)
            default:
                refuse(channel, pairingOnly ? "This link is only for pairing." : "Unexpected message.")
            }
        } catch {
            hostLog("!! Connection error (\(via.rawValue)): \(error)")
            channel.close()
        }
    }

    private func refuse(_ channel: MessageChannel, _ reason: String, noTerminal: Bool? = nil, code: Refused.Code? = nil) {
        hostLog("!! Refused: \(reason)")
        emit(.refused(reason))
        channel.send(.refused, json: Refused(reason: reason, noTerminal: noTerminal, code: code))
        channel.close()
    }

    private func handlePair(_ channel: MessageChannel, _ req: PairRequest) async throws {
        guard req.protocolVersion == portholeProtocolVersion else {
            return refuse(channel, "Version mismatch: update Open0 on both devices.")
        }
        guard let window = consumePairing(token: req.token) else {
            return refuse(channel, "This pairing code is invalid or has expired. Create a new one on the Mac.")
        }
        // The throwaway server goes away however this ends, once the answer is flushed.
        defer {
            let server = window.server
            Task { try? await Task.sleep(for: .seconds(3)); await server.close() }
        }
        guard let key = req.tailcatPublicKey.flatMap(NodePublicKey.init(rawValue:)) else {
            return refuse(channel, "Missing device key.")
        }

        // The code could have been photographed or forwarded, so the person here decides.
        let name = HelpCode.safeName(req.deviceName)
        let allowed = await askToPair(name: name, code: PairingCode.digits(token: window.token, deviceKey: key.rawValue))
        guard allowed else {
            emit(.pairingClosed)
            return refuse(channel, "The Mac didn't allow this device.")
        }
        let device = PairedDevice(id: UUID().uuidString, name: name,
                                  secret: SessionAuth.randomBytes(32), tailcatPublicKey: key.rawValue,
                                  pairedAt: Date(), lastUsed: Date(), info: req.device?.checked)
        // WireGuard-level allowlist: only paired devices can reach the Mac over Tailcat.
        lock.lock(); let server = tailcatServer; let address = tailcatAddress; lock.unlock()
        try await server?.allow(key)
        store.update { $0.devices.append(device) }

        let routes = HostRoutes(tailcatAddress: address?.rawValue, tailscaleEndpoint: tailscaleEndpoint)
        channel.send(.pairResponse, json: PairResponse(hostID: store.snapshot.hostID, hostName: hostName,
                                                       deviceID: device.id, deviceSecret: device.secret,
                                                       routes: routes, port: store.snapshot.settings.port,
                                                       hostsTerminal: TerminalShell.available, device: .current))
        hostLog("✓ Paired \(device.name)")
        emit(.paired(device.name))
        push.notifyAll(.paired)
        emit(.pairingClosed)
        emit(.stateChanged)
        channel.close()
    }

    static let deviceApprovalTimeout: TimeInterval = 90

    private func askToPair(name: String, code: String) async -> Bool {
        let request = PairingRequest(id: UUID(), name: name, code: code)
        let allowed = await withCheckedContinuation { cont in
            lock.lock()
            let old = awaiting
            awaiting = (request, cont)
            lock.unlock()
            old?.answer.resume(returning: false)
            emit(.pairingRequested(request))
            // A tailnet device (no code) can also be allowed from a chosen device. A pairing code can't: the person
            // compares it with the new device's screen, and only the person at the Mac sees both.
            if code.isEmpty {
                approvals.open(ApprovalRequest(id: request.id.uuidString, kind: .device, from: name,
                                               secondsLeft: Int(Self.deviceApprovalTimeout)),
                               deadline: Date().addingTimeInterval(Self.deviceApprovalTimeout)) { [weak self] allow in
                    self?.answerPairing(request, allow: allow)
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.deviceApprovalTimeout))
                self?.answerPairing(request, allow: false)
            }
        }
        if code.isEmpty { approvals.close(request.id.uuidString) }
        return allowed
    }

    /// The answer to `.pairingRequested`. Late or repeated answers do nothing.
    public func answerPairing(_ request: PairingRequest, allow: Bool) {
        lock.lock()
        guard let waiting = awaiting, waiting.request == request else { lock.unlock(); return }
        awaiting = nil
        lock.unlock()
        waiting.answer.resume(returning: allow)
    }

    struct Proof { let key: Data, signature: Data }

    /// Signs the device's nonce, if it sent one.
    private func proof(for hello: Hello, hostID: String, signingKey: Data?) -> Proof? {
        guard let nonce = hello.hostNonce, let signingKey, let key = HostProof.publicKey(signingKey),
              let signature = HostProof.sign(privateKey: signingKey, nonce: nonce, hostID: hostID) else { return nil }
        return Proof(key: key, signature: signature)
    }

    private func handleHello(_ channel: MessageChannel, _ hello: Hello, via: ConnectionMode, peerIP: String?,
                             admitted: () -> Void) async throws {
        guard hello.protocolVersion == portholeProtocolVersion else {
            return refuse(channel, "Version mismatch: update Open0 on both devices.")
        }
        let snap = store.snapshot
        var info: SessionInfo
        var terminalAllowed = false
        /// Nil = not sure enough who this is to hand a shell back to them later.
        var shellKey: String?
        /// Proven to be signed in to Tailscale as this Mac's owner.
        var isOwner = false
        /// A probe from a device the person hasn't allowed yet.
        var needsApproval = false

        switch via {
        case .tailscale:
            // The tailnet ACL already allowed this peer to reach us.
            var peer: TailnetPeer?
            if let peerIP { peer = await TailscaleDetector.whois(peerIP) }
            // Where Tailscale can be asked, a peer it doesn't know isn't on the tailnet.
            if peer == nil, TailscaleDetector.canIdentifyPeers {
                return refuse(channel, "Tailscale on the Mac couldn't identify this device.")
            }
            if snap.settings.onlyMyTailnetUser {
                lock.lock(); let mine = tailscale.loginName; lock.unlock()
                guard let mine, let theirs = peer?.loginName, mine.caseInsensitiveCompare(theirs) == .orderedSame else {
                    // Never name the owner's login: the peer is by definition someone else.
                    return refuse(channel, "This Mac only accepts devices signed in to Tailscale as its owner.")
                }
            }
            if let theirs = peer?.loginName, theirs.contains("@") || theirs.contains("/") {
                lock.lock(); let mine = tailscale.loginName; lock.unlock()
                isOwner = mine?.caseInsensitiveCompare(theirs) == .orderedSame
            }
            let name = peer.map(\.description).flatMap { $0.isEmpty ? nil : $0 } ?? "\(HelpCode.safeName(hello.deviceName)) (unverified name)"
            let login = peer?.loginName?.lowercased()
            let installID = InstallID.isValid(hello.installID) ? hello.installID : nil
            let key = installID ?? "name:\(HelpCode.safeName(hello.deviceName))"
            switch snap.tailnetAccess(installID: installID, key: key, login: login, isOwner: isOwner, probe: hello.probe == true) {
            case .removed:
                store.update { $0.markTold { installID != nil && $0.installID == installID } }
                return refuse(channel, "\(hostName) removed this device.", code: .removed)
            case .allowed:
                if hello.probe != true && hello.kind != .approve { touchTailnet(key, info: hello.device?.checked) }
            case .allowOwner:
                allowTailnet(key: key, name: name, login: login, info: hello.device?.checked)
            case .needsApproval:
                // Answered as before, so the device can add this Mac, but it learns it must ask first.
                needsApproval = true
            case .ask where hello.kind == .approve:
                // Listening for questions never asks the person: only a device already allowed may.
                return refuse(channel, "\(hostName) hasn't allowed this device yet.", code: .needsApproval)
            case .ask:
                // The ACL let this device reach the Mac; the person here decides whether it may use it.
                if hello.canWait == true { channel.send(.waiting) }
                guard await askToPair(name: name, code: "") else {
                    return refuse(channel, "\(hostName) didn't allow this device.", code: .notAllowed)
                }
                allowTailnet(key: key, name: name, login: login, info: hello.device?.checked)
            }
            info = SessionInfo(peerName: name, via: .tailscale, deviceID: nil)
            info.tailnetKey = key
            info.tailnetLogin = login
            terminalAllowed = snap.settings.tailnetTerminal
            if let ip = peerIP, let login = peer?.loginName { shellKey = "tailnet:\(login.lowercased()):\(ip)" }

        case .tailcat:
            guard let deviceID = hello.deviceID, let device = store.device(id: deviceID) else {
                if let id = hello.deviceID {
                    // Its key leaves the allowlist after the grace period, at the next restart (see sweepExpired).
                    // Restarting now would drop everyone else's sessions.
                    store.update { $0.markTold { $0.deviceID == id } }
                }
                return refuse(channel, "\(hostName) removed this device. Scan a new pairing code to add it again.", code: .removed)
            }
            let nonce = SessionAuth.randomBytes(32)
            channel.send(.challenge, json: Challenge(hostName: hostName, nonce: nonce))
            let auth = try await channel.expect(.auth, as: Auth.self)
            guard auth.deviceID == device.id, SessionAuth.verify(mac: auth.mac, secret: device.secret, nonce: nonce) else {
                return refuse(channel, "Authentication failed.")
            }
            info = SessionInfo(peerName: device.name, via: .tailcat, deviceID: device.id)
            terminalAllowed = device.terminalAllowed == true
            shellKey = "device:\(device.id)"
            if hello.probe != true && hello.kind != .approve { touch(deviceID: device.id, info: hello.device?.checked) }
        }
        info.device = hello.device?.checked

        channel.allowLargeFrames()
        admitted()

        if hello.probe == true {
            // "Add this Mac" check from a device: identify ourselves, no session.
            // Only the owner's own devices, which Tailscale shows the same list, get the Macs.
            let macs = hello.findMacs == true && isOwner ? await TailscaleDetector.myMacs() : nil
            var ok = AuthOK(hostID: snap.hostID, hostName: hostName, via: via, peerDescription: info.peerName, displays: [],
                            hostsTerminal: TerminalShell.available, macs: macs)
            ok.device = .current
            ok.needsApproval = needsApproval ? true : nil
            let missing = (CGPreflightScreenCaptureAccess() ? [] : ["screenRecording"])
                + (InputInjector.hasAccessibility(prompt: false) ? [] : ["accessibility"])
            ok.missingPermissions = missing.isEmpty ? nil : missing
            let proof = proof(for: hello, hostID: snap.hostID, signingKey: snap.signingKey)
            ok.hostKey = proof?.key
            ok.hostProof = proof?.signature
            channel.send(.authOK, json: ok)
            channel.close()
            return
        }

        if hello.kind == .approve {
            return await runApprove(channel, hello: hello, info: info, isOwner: isOwner, snap: snap)
        }

        info.kind = hello.kind ?? .screen
        let size = hello.terminalSize ?? TerminalSize(cols: 80, rows: 24)
        var shell: TerminalShell?
        let temporaryKey = shellKey == nil ? "tailnet:\(UUID().uuidString)" : nil
        if info.kind == .terminal {
            guard TerminalShell.available else {
                return refuse(channel, "This Mac has the App Store version of Open0, which can't open a terminal.", noTerminal: true)
            }
            guard terminalAllowed else {
                return refuse(channel, "Terminal is off for this device. Turn it on in Open0 on the Mac.")
            }
            do {
                shell = try self.shell(for: shellKey ?? temporaryKey!, size: size)
            } catch {
                return refuse(channel, "The Mac couldn't open a terminal.")
            }
        }

        // Large frames (keyframes) go in pieces, so the device's urgent messages don't wait behind them.
        if hello.acceptsFragments == true { channel.enableFragments() }
        let session = Session(channel: channel, info: info, hostID: snap.hostID, hostName: hostName,
                              streamConfig: snap.settings.streamConfig,
                              autoRevokeDays: via == .tailcat ? snap.settings.autoRevokeDays : nil,
                              proof: proof(for: hello, hostID: snap.hostID, signingKey: snap.signingKey),
                              hostsCalls: hostsCalls, peerAcceptsCalls: hello.acceptsCalls == true)
        if let link = session.call {
            link.onEvent = { [weak self, weak link] e in
                guard let self, let link else { return }
                self.callEvent(e, link: link, info: info)
            }
        }
        session.onScreenSecond = { [weak self] cutting in self?.onScreenSecond?(cutting) }
        session.shell = shell
        session.permissions = { [store] in store.snapshot.settings }
        session.terminalSize = size
        session.onPushGrant = { [push, store] grant in
            // A device revoked mid-session must not leave a grant behind.
            if let id = info.deviceID, store.device(id: id) == nil { return }
            push.remember(grant, deviceID: info.deviceID, tailnetKey: info.tailnetKey)
        }
        session.onUnlockKey = { [weak self, store] k in
            if let id = info.deviceID, store.device(id: id) == nil { return false }
            var ok = false
            store.update { state in
                guard let list = StoredUnlockKey.adding(k, name: info.peerName, deviceID: info.deviceID, to: state.unlockKeys) else { return }
                state.unlockKeys = list
                ok = true
            }
            self?.emit(.stateChanged)
            return ok
        }
        session.unlockKey = { [store] id in
            store.snapshot.unlockKeys.first { $0.id == id && $0.deviceID == info.deviceID }.map { UnlockKey(id: $0.id, key: $0.key) }
        }
        lock.lock()
        let previous = activeSession
        activeSession = session
        lock.unlock()
        // The permission may have been withdrawn while the shell was starting.
        if info.kind == .terminal, !terminalStillAllowed(info) { session.stop(); endShells { $0 == shellKey ?? temporaryKey } }
        previous?.stop()                 // one controller at a time; newest wins
        if info.kind == .screen { ai.phoneTookOver() }   // a device wins over an AI app
        emit(.sessionStarted(info))
        // Wait for the peer's own grant, so it isn't told about itself.
        Task { [push] in
            try? await Task.sleep(for: .seconds(12))
            push.notifyAll(.connected, except: session.grantID)
        }

        await session.run()
        if let temporaryKey { endShells { $0 == temporaryKey } }

        touch(deviceID: info.deviceID)
        if let key = info.tailnetKey { touchTailnet(key) }
        record(info, totals: session.sentTotals)
        lock.lock()
        if activeSession === session { activeSession = nil }
        lock.unlock()
        emit(.sessionEnded(info))
    }

    // MARK: Approve sessions

    /// How long an `approve` session may stay silent. Devices ping every 20 seconds.
    static let approveIdle: Duration = .seconds(60)

    /// A device the person chose listens for this Mac's questions and answers them. No video, input or shell,
    /// and it never takes over the screen, ends another session or counts as using the Mac.
    private func runApprove(_ channel: MessageChannel, hello: Hello, info: SessionInfo, isOwner: Bool, snap: HostState) async {
        let key: String
        if let id = info.deviceID {
            guard store.device(id: id)?.asks == true else {
                return refuse(channel, "\(hostName) doesn't ask this device. Turn on Ask on This Device in Open0 on the Mac.", code: .notAsked)
            }
            key = id
        } else {
            lock.lock(); let owner = tailscale.loginName; lock.unlock()
            guard let k = info.tailnetKey, isOwner,
                  let d = store.snapshot.tailnetDevices.first(where: { $0.id == k }), d.asks == true, d.canAsk(ownerLogin: owner) else {
                return refuse(channel, "\(hostName) doesn't ask this device. Turn on Ask on This Device in Open0 on the Mac.", code: .notAsked)
            }
            key = k
        }
        var ok = AuthOK(hostID: snap.hostID, hostName: hostName, via: info.via, peerDescription: info.peerName, displays: [],
                        acceptsPush: PushSender.available ? true : nil, kind: .approve)
        ok.device = .current
        let proof = proof(for: hello, hostID: snap.hostID, signingKey: snap.signingKey)
        ok.hostKey = proof?.key
        ok.hostProof = proof?.signature
        channel.send(.authOK, json: ok)

        let listener = approvals.attach(key: key, name: info.peerName, channel: channel)
        emit(.stateChanged)
        defer {
            approvals.detach(listener)
            channel.close()
            emit(.stateChanged)
        }
        do {
            while true {
                let frame = try await withTimeout(Self.approveIdle) { try await channel.nextFrame() }
                switch frame.type {
                case .ping: channel.pong(frame)
                case .approvalAnswer:
                    guard let a = try? frame.decodeJSON(ApprovalAnswer.self) else { continue }
                    // Removed or switched off since it connected: the answer doesn't count.
                    guard stillAsks(key) else { return }
                    if approvals.answer(a, from: listener) {
                        if info.deviceID != nil { touch(deviceID: info.deviceID) } else { touchTailnet(key) }
                    } else {
                        channel.send(.approvalClosed, json: ApprovalClosed(id: a.id))
                    }
                case .pushGrant:
                    if let g = try? frame.decodeJSON(PushGrant.self), stillAsks(key) {
                        push.remember(g, deviceID: info.deviceID, tailnetKey: info.tailnetKey)
                    }
                default: break
                }
            }
        } catch WireError.closed {
            // normal disconnect
        } catch {
            hostLog("!! Approve session ended: \(error)")
        }
    }

    private func stillAsks(_ key: String) -> Bool {
        let s = store.snapshot
        return s.devices.contains { $0.id == key && $0.asks == true } || s.tailnetDevices.contains { $0.id == key && $0.asks == true }
    }

    private func record(_ info: SessionInfo, totals: (frames: Int, bytes: Int)) {
        let seconds = max(0, Int(Date().timeIntervalSince(info.startedAt).rounded()))
        let screen = info.kind == .screen && seconds > 0 && totals.frames > 0
        let entry = ConnectionRecord(deviceName: info.peerName, deviceKey: info.deviceID ?? info.tailnetKey,
                                     startedAt: info.startedAt, seconds: seconds, via: info.via, kind: info.kind,
                                     averageMbps: screen ? Double(totals.bytes) * 8 / Double(seconds) / 1_000_000 : nil,
                                     averageFPS: screen ? Double(totals.frames) / Double(seconds) : nil)
        store.update { state in
            state.history.insert(entry, at: 0)
            if state.history.count > ConnectionRecord.keep { state.history.removeLast(state.history.count - ConnectionRecord.keep) }
        }
    }

    private func allowTailnet(key: String, name: String, login: String?, info: DeviceInfo?) {
        store.update { state in
            state.tailnetDevices.removeAll { $0.id == key }
            state.tailnetDevices.append(TailnetDevice(id: key, name: name, login: login, allowedAt: Date(), lastUsed: Date(), info: info))
        }
        hostLog("✓ Allowed \(name) over Tailscale")
        emit(.allowed(name))
        emit(.stateChanged)
    }

    private func touchTailnet(_ key: String, info: DeviceInfo? = nil) {
        store.update { state in
            if let i = state.tailnetDevices.firstIndex(where: { $0.id == key }) {
                state.tailnetDevices[i].lastUsed = Date()
                if let info { state.tailnetDevices[i].info = info }
            }
        }
    }
}
