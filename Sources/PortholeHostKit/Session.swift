// SPDX-License-Identifier: Apache-2.0
// One authenticated client: stream the screen out, apply input coming in.

import Foundation
import PortholeCore
import ScreenCaptureKit

public struct SessionInfo: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public var peerName: String          // "You · iPhone" or the paired device name
    public var via: ConnectionMode
    public var deviceID: String?         // Tailcat-paired device, if any
    public var tailnetKey: String?       // device allowed over Tailscale, if any
    /// The Tailscale login whois reported for this connection (lowercased). Nil where whois can't run.
    public var tailnetLogin: String?
    public var kind: SessionKind = .screen
    public var startedAt = Date()
    /// What the device said it is. Only for show.
    public var device: DeviceInfo?
}

final class Session: @unchecked Sendable {
    let channel: MessageChannel
    let info: SessionInfo
    let hostID: String
    let hostName: String
    let streamConfig: ScreenStreamer.Config
    let autoRevokeDays: Int?
    /// Set before `run()` for a terminal session.
    var shell: TerminalShell?
    var terminalSize = TerminalSize(cols: 80, rows: 24)

    /// Set before `run()`. Called for a grant the peer sends, at most once per session.
    var onPushGrant: ((PushGrant) -> Void)?
    /// Set before `run()`. Keys shared with devices that saved this Mac's password.
    var onUnlockKey: ((UnlockKey) -> Bool)?
    var unlockKey: ((String) -> UnlockKey?)?
    /// Set before `run()`. Read each time, so switching something off works at once.
    var permissions: () -> HostSettings = { HostSettings() }
    private let nonce = SessionAuth.randomBytes(32)
    private var unlockUsed = false
    private let grantLock = NSLock()
    private var _grantID: String?
    var grantID: String? { grantLock.lock(); defer { grantLock.unlock() }; return _grantID }

    /// Clients ping every second, so a quiet one is gone.
    static let silenceLimit: TimeInterval = 20
    private let heardLock = NSLock()
    private var lastHeard = Date()
    private var stopped = false

    private func nextFrame() async throws -> Frame {
        let frame = try await channel.nextFrame()
        // After Disconnect nothing more is applied, even what already arrived.
        if heardLock.withLock({ lastHeard = Date(); return stopped }) { throw WireError.closed }
        return frame
    }

    private var level = QualityLevel.high
    private let injector = InputInjector()
    private let textFocus = TextFocus()
    private var streamer: ScreenStreamer?
    /// Off while the client draws the pointer itself. Kept when capture restarts.
    private let pointerShown = LockedValue(true)
    private let statsLock = NSLock()
    private var sentFrames = 0, sentBytes = 0
    private func countFrame(bytes: Int) { statsLock.withLock { sentFrames += 1; sentBytes += bytes } }
    /// Video frames and bytes encoded for this session, for its history entry.
    var sentTotals: (frames: Int, bytes: Int) { statsLock.withLock { (sentFrames, sentBytes) } }
    private let (restarts, restartSignal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    /// Serializes starting and stopping capture: quality changes and restarts can meet.
    private let turn = AsyncTurn()
    /// Changed only inside `turn`. Nil = the main display.
    private var chosenDisplay: CGDirectDisplayID?
    private let sizes = DisplaySizes.shared
    private let audioTurn = AsyncTurn()
    private var audio: AudioStreamer?
    private var files: FileTransfers?
    private let clipboardQueue = DispatchQueue(label: "porthole.clipboard")
    private var clipboardAsked = Date.distantPast
    private var toldNotShared = false

    /// The Mac's public key and its signature over the device's nonce, if it sent one.
    private let proof: HostServer.Proof?
    /// This session's call, when the Mac's app takes calls and the device said `acceptsCalls`. Nil in the CLI.
    let call: CallLink?
    /// Whether the Mac's app takes calls at all (`AuthOK.acceptsCalls`).
    let hostsCalls: Bool
    /// Whether the Mac's camera should yield to the screen, once a second.
    var onScreenSecond: ((_ cutting: Bool) -> Void)?

    init(channel: MessageChannel, info: SessionInfo, hostID: String, hostName: String, streamConfig: ScreenStreamer.Config,
         autoRevokeDays: Int? = nil, proof: HostServer.Proof? = nil, hostsCalls: Bool = false, peerAcceptsCalls: Bool = false) {
        self.proof = proof
        self.hostsCalls = hostsCalls
        self.call = hostsCalls && peerAcceptsCalls ? CallLink(channel: channel, peerAccepts: true) : nil
        self.channel = channel
        self.info = info
        self.hostID = hostID
        self.hostName = hostName
        self.streamConfig = streamConfig
        self.autoRevokeDays = autoRevokeDays
    }

    func stop() {
        heardLock.withLock { stopped = true }
        call?.close()
        channel.close()
    }

    /// The camera's share of the link comes off the screen's ceiling while a call sends video.
    func setCallBudget(_ bits: Int) {
        Task { await turn.take { streamer?.setCallBudget(bits) } }
        callBudget.withLock { $0 = bits }
    }
    private let callBudget = LockedValue(0)

    func run() async {
        hostLog("▶︎ \(info.kind.rawValue) session started: \(info.peerName) via \(info.via.rawValue)")
        heardLock.withLock { lastHeard = Date() }
        let watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.heardLock.withLock({ self.lastHeard })) > Self.silenceLimit {
                    hostLog("!! No sign of \(self.info.peerName); ending the session")
                    self.channel.close()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        if info.kind == .terminal {
            await runTerminal()
        } else {
            await runScreen()
        }
        call?.close()
        channel.close()
        hostLog("■ Session ended: \(info.peerName) after \(Int(Date().timeIntervalSince(info.startedAt)))s")
    }

    private func authOK(displays: [DisplayInfo], display: UInt32? = nil) -> AuthOK {
        var ok = AuthOK(hostID: hostID, hostName: hostName, via: info.via, peerDescription: info.peerName, displays: displays,
               autoRevokeDays: autoRevokeDays, acceptsPush: PushSender.available, kind: info.kind,
               acceptsQuality: info.kind == .screen, hostsTerminal: TerminalShell.available, acceptsUnlock: info.kind == .screen)
        ok.device = .current
        ok.hostKey = proof?.key
        ok.hostProof = proof?.signature
        ok.acceptsFragments = true
        ok.acceptsCalls = hostsCalls ? true : nil
        guard info.kind == .screen else { return ok }
        let p = permissions()
        // Always offered, and checked on every use: turning the setting on works without reconnecting, and while it
        // is off the other device is told where to turn it on instead of finding no clipboard at all.
        ok.acceptsClipboard = true
        ok.acceptsAudio = p.shareAudio
        ok.acceptsDisplays = true
        ok.acceptsPointer = true
        ok.acceptsFit = p.allowResize
        ok.display = display
        return ok
    }

    // MARK: Clipboard and files

    /// Nothing comes from or goes to a locked Mac.
    private var sharing: Bool { permissions().shareClipboard && !LockScreen.isLocked }
    private static let notShared = "On this computer, turn on Copy, paste and exchange files in Open0's settings (Permissions), and unlock it."

    private func makeFiles() -> FileTransfers {
        let files = FileTransfers(channel: channel)
        let name = info.peerName
        files.destination = { [weak self] _ in
            guard self?.sharing == true else { throw WireError.unexpected(Self.notShared) }
            return MacClipboard.downloads
        }
        files.allowed = { [weak self] in self?.sharing == true }
        let channel = self.channel
        files.onUnsendable = { name, why in
            if let d = ClipboardContent.unavailable("\(name): \(why)").encoded() { channel.send(.clipboard, d) }
        }
        files.prepare = { MacClipboard.quarantine($0) }
        files.onEvent = { event in
            switch event {
            case .received: hostLog("Received a file from \(name)")
            case .sent: hostLog("Sent a file to \(name)")
            default: break
            }
        }
        return files
    }

    private func sendClipboard() {
        guard Date().timeIntervalSince(clipboardAsked) > 0.3 else { return }
        clipboardAsked = Date()
        let channel = self.channel
        func reply(_ c: ClipboardContent) { if let d = c.encoded() { channel.send(.clipboard, d) } }
        guard sharing else { return reply(.unavailable(Self.notShared)) }
        // macOS may ask the person at the Mac first, so never on the reader.
        clipboardQueue.async { [weak self] in
            let found = MacClipboard.read()
            guard let self, self.sharing else { return reply(.unavailable(Self.notShared)) }     // it may have taken a while
            switch found {
            case .content(let c): reply(c)
            case .files(let urls):
                let files = urls.filter { !$0.hasDirectoryPath }
                if files.isEmpty { return reply(.unavailable("Folders can't be sent. Compress it first.")) }
                self.files?.send(files)
            }
        }
    }

    // MARK: Sound

    private func setAudio(_ on: Bool) async {
        await audioTurn.take {
            if let a = audio { audio = nil; await a.stop() }
            guard on, permissions().shareAudio, !heardLock.withLock({ stopped }) else { return }
            let a = AudioStreamer()
            let channel = self.channel
            a.onFormat = { channel.send(.audioFormat, $0.encoded()) }
            let allowed = permissions
            a.onPacket = { if allowed().shareAudio { channel.sendSound($0) } }
            a.onStopped = { [weak self, weak a] in
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if let self, let a, self.audio === a { await self.setAudio(true) }
                }
            }
            do {
                try await a.start(display: try await ScreenStreamer.find(nil))
                audio = a
            } catch {
                hostLog("!! Could not capture sound: \(error.localizedDescription)")
                await a.stop()
            }
        }
    }

    // MARK: Displays

    private func sendDisplays() async {
        let id = injector.displayID
        channel.send(.displays, json: DisplayList(displays: await MacDisplays.list(), current: id, fitted: sizes.isFitted(id)))
    }

    private func change(_ r: DisplayRequest) async {
        await turn.take {
            guard !heardLock.withLock({ stopped }) else { return }
            if let id = r.id, MacDisplays.activeIDs.contains(id) {
                let leaving = chosenDisplay ?? CGMainDisplayID()
                chosenDisplay = id
                // Don't leave a display we fitted stuck at its reduced size once we stop watching it.
                if id != leaving { sizes.restore(leaving) }
            }
            await streamer?.stop()
            let id = chosenDisplay ?? CGMainDisplayID()
            if let w = r.fitWidth, let h = r.fitHeight {
                let resized: Bool
                if w == 0, h == 0 {
                    resized = sizes.isFitted(id)
                    sizes.restore(id)
                } else {
                    resized = permissions().allowResize && sizes.fit(id, width: w, height: h, for: self)
                }
                if resized { try? await Task.sleep(for: .seconds(1)) }        // windows and the menu bar move
            }
            do {
                let display = try await ScreenStreamer.awakeDisplay(chosenDisplay)
                if let c = chosenDisplay, c != display.displayID { chosenDisplay = nil }     // unplugged
                injector.displayID = display.displayID
                try await makeStreamer(display, level).start()
            } catch {
                hostLog("!! Could not change the display: \(error.localizedDescription)")
                restartSignal.yield()
            }
        }
        await sendDisplays()
    }

    private func takePushGrant(_ frame: Frame) {
        guard grantID == nil, let g = try? frame.decodeJSON(PushGrant.self), g.isValid else { return }
        grantLock.withLock { _grantID = g.id }
        onPushGrant?(g)
    }

    /// No screen capture and no input injection here, so neither permission is needed.
    private func runTerminal() async {
        guard let shell else { return }
        let awake = AwakeHold(display: false, reason: "Open0: a device has a terminal open")
        defer { withExtendedLifetime(awake) {} }
        channel.send(.authOK, json: authOK(displays: []))
        shell.attach(channel, size: terminalSize)
        defer { shell.detach(channel) }
        do {
            while true {
                let frame = try await nextFrame()
                switch frame.type {
                case .terminalData: shell.write(frame.payload)
                case .terminalResize:
                    if let s = try? frame.decodeJSON(TerminalSize.self) { shell.resize(s) }
                case .pushGrant: takePushGrant(frame)
                case .ping: channel.pong(frame)
                default: call?.handle(frame)
                }
            }
        } catch WireError.closed {
            // normal disconnect
        } catch {
            hostLog("!! Session error: \(error)")
        }
    }

    private func watchLock() -> Task<Void, Never> {
        Task { [weak self, channel, nonce] in
            var last: Bool?
            var displays = MacDisplays.activeIDs
            while !Task.isCancelled {
                let now = MacDisplays.activeIDs
                if now != displays { displays = now; await self?.sendDisplays() }
                let locked = LockScreen.isLocked
                if locked != last { channel.send(.lockState, json: LockState(locked: locked, nonce: nonce)) }
                last = locked
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func takeUnlock(_ frame: Frame) {
        let channel = self.channel, name = info.peerName
        let reply: @Sendable (UnlockResult.Outcome) -> Void = { outcome in
            hostLog("Saved password from \(name): \(outcome.rawValue)")
            channel.send(.unlockResult, json: UnlockResult(outcome))
        }
        guard !unlockUsed, let r = try? frame.decodeJSON(UnlockRequest.self) else { return reply(.refused) }
        unlockUsed = true                               // a wrong one can't be tried over and over
        guard let key = unlockKey?(r.id), let password = UnlockSeal.open(r.sealed, key: key, nonce: nonce, hostID: hostID) else {
            return reply(.unknownKey)
        }
        injector.unlock(password, done: reply)
    }

    private func makeStreamer(_ display: SCDisplay, _ level: QualityLevel) -> ScreenStreamer {
        let s = ScreenStreamer(display: display, config: streamConfig.at(level))
        let channel = self.channel
        s.shouldEncode = { channel.pendingDroppable < 2 }
        s.setPointer(shown: pointerShown.withLock { $0 })
        let budget = callBudget.withLock { $0 }
        if budget > 0 { s.setCallBudget(budget) }
        s.onSecond = { [weak self] cutting in self?.onScreenSecond?(cutting) }
        // Not for a stream that has already been replaced.
        s.onStopped = { [weak self, weak s] in if let self, let s, self.streamer === s { self.restartSignal.yield() } }
        s.onFormat = { format in channel.send(.videoFormat, format.encoded()) }
        s.onFrame = { [weak self] frame in
            let data = frame.encoded()
            self?.countFrame(bytes: data.count)
            channel.send(.videoFrame, data, droppable: true, maxPending: .max)
        }
        streamer = s
        return s
    }

    private func runScreen() async {
        // A display that is off gives a black picture, and the lock screen turns it off quickly.
        let awake = AwakeHold(display: true, reason: "Open0: a device is viewing this Mac")
        defer { withExtendedLifetime(awake) {} }
        var restarter: Task<Void, Never>?
        var lockWatch: Task<Void, Never>?
        defer { restarter?.cancel(); lockWatch?.cancel() }
        do {
            if sizes.take(for: self) { try? await Task.sleep(for: .seconds(1)) }        // left by the session this one replaces
            let display = try await ScreenStreamer.awakeDisplay()
            injector.displayID = display.displayID
            let channel = self.channel, textFocus = self.textFocus
            textFocus.onChange = { channel.send(.textFocus, json: TextFocusState(typing: $0)) }
            injector.onClick = { textFocus.clicked(at: $0) }
            let first = makeStreamer(display, level)
            let files = makeFiles()
            self.files = files
            channel.send(.authOK, json: authOK(displays: await MacDisplays.list(), display: display.displayID))
            try await first.start()
            lockWatch = watchLock()
            restarter = Task { [weak self] in
                guard let restarts = self?.restarts else { return }
                for await _ in restarts {
                    guard let self, !Task.isCancelled else { return }
                    await self.restartCapture()
                }
            }

            while true {
                let frame = try await nextFrame()
                switch frame.type {
                case .input:
                    if let event = try? frame.decodeJSON(InputEvent.self) { injector.handle(event) }
                case .pushGrant:
                    takePushGrant(frame)
                case .unlockKey:
                    if let k = try? frame.decodeJSON(UnlockKey.self), onUnlockKey?(k) == true {
                        channel.send(.unlockReady, json: UnlockReady(id: k.id))
                    }
                case .unlock:
                    takeUnlock(frame)
                case .ping:
                    channel.pong(frame)
                case .requestKeyframe:
                    streamer?.requestKeyframe()
                case .pointer:
                    if let on = try? frame.decodeJSON(PointerRequest.self).shown {
                        pointerShown.withLock { $0 = on }
                        streamer?.setPointer(shown: on)
                    }
                case .clipboardRequest:
                    sendClipboard()
                case .clipboard:
                    if sharing, let c = try? ClipboardContent(decoding: frame.payload) { MacClipboard.write(c) }
                    else if !sharing, !toldNotShared, let d = ClipboardContent.unavailable(Self.notShared).encoded() {
                        toldNotShared = true            // once a session: the shared clipboard sends often
                        channel.send(.clipboard, d)
                    }
                case .fileOffer, .fileAnswer, .fileAck, .fileData:
                    files.handle(frame)
                case .audio:
                    if let on = try? frame.decodeJSON(AudioRequest.self).on { await setAudio(on) }
                case .selectDisplay:
                    if let r = try? frame.decodeJSON(DisplayRequest.self) { await change(r) }
                case .quality:
                    guard let wanted = try? frame.decodeJSON(QualityRequest.self).level, wanted != level else { break }
                    await turn.take {
                        let before = level
                        level = wanted
                        await streamer?.stop()          // the old frames are all queued before the new format
                        do {
                            try await makeStreamer(try await ScreenStreamer.awakeDisplay(chosenDisplay), wanted).start()
                        } catch {
                            hostLog("!! Could not change quality: \(error.localizedDescription)")
                            level = before
                            restartSignal.yield()
                        }
                    }
                default:
                    call?.handle(frame)
                }
            }
        } catch WireError.closed {
            // normal disconnect
        } catch {
            hostLog("!! Session error: \(error)")
            if !(error is WireError) {
                channel.send(.refused, json: Refused(reason: "Host error: \(error.localizedDescription)"))
            }
        }
        restarter?.cancel()
        restartSignal.finish()
        textFocus.stop()
        injector.releaseEverything()
        lockWatch?.cancel()
        // Not waited for: a disk, or macOS asking about Downloads, must not keep the screen being captured.
        if let f = files { DispatchQueue.global(qos: .utility).async { f.close() } }
        await setAudio(false)
        await turn.take {
            await streamer?.stop()
            sizes.end(for: self)
        }
    }

    /// Capture ended by itself: bring it back, or say why it can't.
    private func restartCapture() async {
        await turn.take {
            guard !heardLock.withLock({ stopped }) else { return }
            await streamer?.stop()
            for wait in [0.3, 1, 3] {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, !heardLock.withLock({ stopped }) else { return }
                do {
                    let display = try await ScreenStreamer.awakeDisplay(chosenDisplay)
                    if let c = chosenDisplay, c != display.displayID { chosenDisplay = nil }     // unplugged
                    injector.displayID = display.displayID
                    try await makeStreamer(display, level).start()
                    await sendDisplays()
                    return
                } catch {
                    hostLog("!! Could not restart capture: \(error.localizedDescription)")
                    await streamer?.stop()
                }
            }
            channel.send(.refused, json: Refused(reason: "The Mac's screen can't be captured any more."))
            channel.close()
        }
    }

}

/// One at a time, in order.
actor AsyncTurn {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take(_ work: () async -> Void) async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
        await work()
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

/// A value behind a lock.
final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}
