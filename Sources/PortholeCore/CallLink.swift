// SPDX-License-Identifier: Apache-2.0
// One session's call, on one side: the rules of `CallMachine` tied to a `MessageChannel`. The same on the iPhone, the
// Mac host, the Mac client and in Get Help. The apps hand it call frames and act on its events; it holds no camera,
// microphone or picture, so nothing here can record.

import Foundation

public final class CallLink: @unchecked Sendable {
    public enum Event: Sendable, Equatable {
        /// The other side invites. Ask the person (or the setting), then call `answer`.
        case ringing(CallInvite)
        /// Our invite is waiting for the other side.
        case calling(video: Bool)
        /// The call is live: start the microphone, and the camera if `sendVideo`.
        case started(sendVideo: Bool, peerVideo: Bool)
        /// The other side declined, didn't answer, or cancelled its invite.
        case declined(CallAnswer.Reason?)
        /// The call is over: stop the camera and the microphone.
        case ended(CallEnd.Reason?, byPeer: Bool, seconds: Int)
        case peerState(CallState)
    }

    /// Call media from the other side, only while the call is live.
    public enum Media: Sendable {
        case videoFormat(VideoFormat)
        case videoFrame(VideoFrame)
        case keyframeRequest
        case audioFormat(CallAudioFormat)
        case audioPacket(Data)
    }

    private let channel: MessageChannel
    private let lock = NSLock()
    private var machine = CallMachine()
    private var timer: DispatchSourceTimer?
    private var liveSince: Date?
    private var closed = false

    /// Set before use. Called on any thread; the app hops to its own.
    public var onEvent: (@Sendable (Event) -> Void)?
    public var onMedia: (@Sendable (Media) -> Void)?

    /// Whether the other side said `acceptsCalls`. Nothing is sent to a side that didn't.
    public let peerAccepts: Bool

    public init(channel: MessageChannel, peerAccepts: Bool) {
        self.channel = channel
        self.peerAccepts = peerAccepts
    }

    public var phase: CallMachine.Phase { lock.withLock { machine.phase } }
    public var isLive: Bool { lock.withLock { machine.isLive } }
    public var callID: Data? { lock.withLock { machine.id } }

    // MARK: Ours

    /// Invites the other side. False when it can't take calls or a call is already open.
    @discardableResult
    public func invite(video: Bool, premium: Bool? = nil) -> Bool {
        guard peerAccepts else { return false }
        let invite: CallInvite? = lock.withLock { closed ? nil : machine.invite(video: video, premium: premium) }
        guard let invite else { return false }
        channel.send(.callInvite, json: invite)
        startTimer()
        onEvent?(.calling(video: video))
        return true
    }

    /// Answers a ringing call. `video: false` answers without the camera.
    public func answer(accept: Bool, video: Bool = true, reason: CallAnswer.Reason? = nil) {
        let a: CallAnswer? = lock.withLock { machine.answer(accept: accept, video: video, reason: reason) }
        guard let a else { return }
        channel.send(.callAnswer, json: a)
        if accept {
            guard case .live(_, let send, let peer, _) = phase else { return }
            lock.withLock { liveSince = Date() }
            onEvent?(.started(sendVideo: send, peerVideo: peer))
        } else {
            stopTimer()
        }
    }

    /// Ends the call or cancels our invite. Also call when the session ends.
    public func end(_ reason: CallEnd.Reason = .hungUp) {
        let (e, seconds): (CallEnd?, Int) = lock.withLock {
            let wasLive = machine.isLive
            let e = machine.end(reason)
            let s = wasLive ? Int(Date().timeIntervalSince(liveSince ?? Date())) : 0
            liveSince = nil
            return (e, s)
        }
        stopTimer()
        guard let e else { return }
        channel.dropQueuedCallMedia()
        channel.send(.callEnd, json: e)
        onEvent?(.ended(reason, byPeer: false, seconds: seconds))
    }

    /// The session is over: end any call, send nothing more.
    public func close() {
        end(.sessionEnded)
        lock.withLock { closed = true }
        stopTimer()
    }

    public func sendState(mic: Bool, camera: Bool, paused: CallState.CameraPause? = nil) {
        guard let id = callID, isLive else { return }
        channel.send(.callState, json: CallState(id: id, mic: mic, camera: camera, cameraPaused: paused))
    }

    // Media out, only while live.

    public func sendVideoFormat(_ f: VideoFormat) { if isLive { channel.send(.callVideoFormat, f.encoded()) } }
    /// Never refused for being behind: check `canSendVideo` before encoding instead.
    public func sendVideoFrame(_ f: VideoFrame) { if isLive { channel.sendCallVideo(f.encoded()) } }
    public func sendAudioFormat(_ f: CallAudioFormat) { if isLive { channel.send(.callAudioFormat, f.encoded()) } }
    public func sendAudioPacket(_ p: Data) { if isLive { channel.sendCallAudio(p) } }
    public func requestKeyframe() { if isLive { channel.send(.callKeyframe) } }
    /// At most one camera frame waits (never drop an encoded frame: skip encoding instead).
    public var canSendVideo: Bool { isLive && channel.pendingCallVideo < 1 }

    // MARK: Theirs

    /// Hands a call frame (types 88–96) to the link. Returns false for any other type.
    @discardableResult
    public func handle(_ frame: Frame) -> Bool {
        let callTypes: ClosedRange<UInt8> = MessageType.callInvite.rawValue...MessageType.callAudioPacket.rawValue
        // A side that didn't say `acceptsCalls` can't start one either; its call frames are read and ignored.
        if !peerAccepts { return callTypes.contains(frame.type.rawValue) }
        switch frame.type {
        case .callInvite:
            guard let invite = try? frame.decodeJSON(CallInvite.self) else { return true }
            let effect: CallMachine.Effect = lock.withLock {
                closed ? .reply(CallAnswer(id: invite.id, accept: false, reason: .unavailable)) : machine.received(invite)
            }
            apply(effect, invite: invite)
        case .callAnswer:
            guard let answer = try? frame.decodeJSON(CallAnswer.self) else { return true }
            let effect = lock.withLock { machine.received(answer) }
            apply(effect, invite: nil)
        case .callEnd:
            guard let end = try? frame.decodeJSON(CallEnd.self) else { return true }
            let (effect, seconds): (CallMachine.Effect, Int) = lock.withLock {
                let s = machine.isLive ? Int(Date().timeIntervalSince(liveSince ?? Date())) : 0
                let e = machine.received(end)
                if case .none = e {} else { liveSince = nil }
                return (e, s)
            }
            if case .stop(let r) = effect { stopTimer(); channel.dropQueuedCallMedia(); onEvent?(.ended(r, byPeer: true, seconds: seconds)) }
            if case .declined = effect { stopTimer(); onEvent?(.declined(nil)) }
        case .callState:
            guard isLive, let s = try? frame.decodeJSON(CallState.self), s.id == callID else { return true }
            onEvent?(.peerState(s))
        case .callVideoFormat:
            if isLive, let f = try? VideoFormat(decoding: frame.payload) { onMedia?(.videoFormat(f)) }
        case .callVideoFrame:
            if isLive, let f = try? VideoFrame(decoding: frame.payload) { onMedia?(.videoFrame(f)) }
        case .callKeyframe:
            if isLive { onMedia?(.keyframeRequest) }
        case .callAudioFormat:
            if isLive, let f = try? CallAudioFormat(decoding: frame.payload) { onMedia?(.audioFormat(f)) }
        case .callAudioPacket:
            if isLive, frame.payload.count <= 4096 { onMedia?(.audioPacket(frame.payload)) }
        default:
            return false
        }
        return true
    }

    private func apply(_ effect: CallMachine.Effect, invite: CallInvite?) {
        switch effect {
        case .none: break
        case .reply(let a): channel.send(.callAnswer, json: a)
        case .ring:
            startTimer()
            if let invite { onEvent?(.ringing(invite)) }
        case .start:
            guard case .live(_, let send, let peer, _) = phase else { return }
            lock.withLock { liveSince = Date() }
            onEvent?(.started(sendVideo: send, peerVideo: peer))
        case .stop(let r):
            stopTimer()
            channel.dropQueuedCallMedia()
            onEvent?(.ended(r, byPeer: true, seconds: 0))
        case .declined(let r):
            stopTimer()
            onEvent?(.declined(r))
        }
    }

    // MARK: Timeouts

    private func startTimer() {
        lock.lock()
        guard timer == nil else { lock.unlock(); return }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        lock.unlock()
        t.resume()
    }

    private func stopTimer() {
        let t: DispatchSourceTimer? = lock.withLock { let t = timer; timer = nil; return t }
        t?.cancel()
    }

    /// Also callable from tests.
    func tick(now: Date = Date()) {
        let (effect, id): (CallMachine.Effect, Data?) = lock.withLock { let id = machine.id; return (machine.tick(now: now), id) }
        switch effect {
        case .reply(let a):
            channel.send(.callAnswer, json: a)
            stopTimer()
            onEvent?(.declined(.timeout))
        case .declined(let r):
            // Our invite went unanswered: make sure the other side stops ringing.
            if let id { channel.send(.callEnd, json: CallEnd(id: id, reason: .hungUp)) }
            stopTimer()
            onEvent?(.declined(r))
        default:
            if isLive { stopTimer() }
        }
    }
}
