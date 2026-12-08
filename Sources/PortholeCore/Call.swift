// SPDX-License-Identifier: Apache-2.0
// Calls during a session (docs/VIDEO-CALL.md, docs/PROTOCOL.md). Either side invites, the other answers; media flows
// only between an accepting `callAnswer` and `callEnd`. One call per session. Calls are never recorded.

import Foundation

public struct CallInvite: Codable, Sendable, Equatable {
    /// 16 random bytes, the same in every message about this call.
    public var id: Data
    /// False for voice only.
    public var video: Bool
    /// The calling device has Premium. The Mac honors a device's auto-answer switch only when this is true.
    public var premium: Bool?
    public init(id: Data = CallInvite.newID(), video: Bool, premium: Bool? = nil) {
        self.id = id
        self.video = video
        self.premium = premium
    }

    public static func newID() -> Data {
        Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    }

    public var isValid: Bool { id.count == 16 }
}

public struct CallAnswer: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        case declined, busy, timeout, noPermission, unavailable
    }
    public var id: Data
    public var accept: Bool
    /// With `accept`: whether the answering side sends its camera.
    public var video: Bool?
    public var reason: Reason?
    public init(id: Data, accept: Bool, video: Bool? = nil, reason: Reason? = nil) {
        self.id = id
        self.accept = accept
        self.video = video
        self.reason = reason
    }
}

public struct CallEnd: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        /// The person ended it (or cancelled the invite).
        case hungUp
        /// The session is ending.
        case sessionEnded
        /// The camera or microphone stopped working.
        case failed
    }
    public var id: Data
    public var reason: Reason?
    public init(id: Data, reason: Reason? = nil) {
        self.id = id
        self.reason = reason
    }
}

/// What the other side shows as "muted" and "camera off".
public struct CallState: Codable, Sendable, Equatable {
    public var id: Data
    public var mic: Bool
    public var camera: Bool
    /// The camera stopped because the app left the screen or the link is slow, not because the person turned it off.
    public var cameraPaused: CameraPause?
    public enum CameraPause: String, Codable, Sendable { case background, slowConnection }
    public init(id: Data, mic: Bool, camera: Bool, cameraPaused: CameraPause? = nil) {
        self.id = id
        self.mic = mic
        self.camera = camera
        self.cameraPaused = cameraPaused
    }
}

public enum CallAudioCodec: UInt8, Sendable {
    case aacELD = 1
    case opus = 2
}

/// Binary: codec u8 | then `AudioFormat`'s layout (sampleRate u32 | channels u8 | framesPerPacket u16 | cookie).
/// Opus carries no cookie (the AudioToolbox decoder refuses the encoder's).
public struct CallAudioFormat: Sendable, Equatable {
    public var codec: CallAudioCodec
    public var format: AudioFormat
    public init(codec: CallAudioCodec, format: AudioFormat) {
        self.codec = codec
        self.format = format
    }

    public func encoded() -> Data {
        var d = Data([codec.rawValue])
        d.append(format.encoded())
        return d
    }

    public init(decoding data: Data) throws {
        guard let first = data.first, let codec = CallAudioCodec(rawValue: first) else { throw WireError.unexpected("call audio codec") }
        self.codec = codec
        self.format = try AudioFormat(decoding: data.dropFirst())
    }
}

/// The rules of one session's call, the same on every side. Pure: the apps keep it and act on what it returns.
///
/// * One call per session; a second invite while one is open gets `busy`.
/// * Both sides inviting at once: the invite with the lower id wins. The side whose invite lost drops it and rings
///   for the other one; the winner ignores the losing invite, so neither side is left busy.
/// * Media is accepted only while `isLive` (between an accepting answer and the end).
/// * An invite not answered in `ringTimeout` counts as declined (`timeout`).
public struct CallMachine: Sendable, Equatable {
    public static let ringTimeout: TimeInterval = 30

    public enum Phase: Sendable, Equatable {
        case idle
        /// We invited; waiting for the other side.
        case calling(id: Data, video: Bool, since: Date)
        /// They invited; waiting for our person (or our setting).
        case ringing(id: Data, video: Bool, premium: Bool, since: Date)
        case live(id: Data, sendVideo: Bool, peerVideo: Bool, since: Date)
    }

    /// What the caller should do after an event.
    public enum Effect: Sendable, Equatable {
        case none
        /// Send this answer (busy, timeout, …).
        case reply(CallAnswer)
        /// Ask the person (or the auto-answer setting).
        case ring
        /// Start the camera (if `sendVideo`) and the microphone.
        case start
        /// Stop the camera and the microphone; the call is over.
        case stop(CallEnd.Reason?)
        /// The other side declined or couldn't answer.
        case declined(CallAnswer.Reason?)
    }

    public private(set) var phase: Phase = .idle
    public init() {}

    public var id: Data? {
        switch phase {
        case .idle: return nil
        case .calling(let id, _, _), .ringing(let id, _, _, _), .live(let id, _, _, _): return id
        }
    }

    public var isLive: Bool { if case .live = phase { return true } else { return false } }

    /// We invite. Nil when a call is already open.
    public mutating func invite(video: Bool, premium: Bool? = nil, now: Date = Date()) -> CallInvite? {
        guard case .idle = phase else { return nil }
        let invite = CallInvite(video: video, premium: premium)
        phase = .calling(id: invite.id, video: video, since: now)
        return invite
    }

    /// They invite.
    public mutating func received(_ invite: CallInvite, now: Date = Date()) -> Effect {
        guard invite.isValid else { return .none }
        guard case .idle = phase else {
            if id == invite.id { return .none }
            if case .calling(let ours, _, _) = phase {
                // Both invited at once. Ours wins: the other side rings for it. Theirs wins: we ring for it.
                if ours.lexicographicallyPrecedes(invite.id) { return .none }
                phase = .ringing(id: invite.id, video: invite.video, premium: invite.premium == true, since: now)
                return .ring
            }
            return .reply(CallAnswer(id: invite.id, accept: false, reason: .busy))
        }
        phase = .ringing(id: invite.id, video: invite.video, premium: invite.premium == true, since: now)
        return .ring
    }

    /// Our person (or setting) answers a ringing call. Returns the message to send.
    public mutating func answer(accept: Bool, video: Bool = true, reason: CallAnswer.Reason? = nil, now: Date = Date()) -> CallAnswer? {
        guard case .ringing(let id, let theirVideo, _, _) = phase else { return nil }
        if accept {
            phase = .live(id: id, sendVideo: video, peerVideo: theirVideo, since: now)
            return CallAnswer(id: id, accept: true, video: video)
        }
        phase = .idle
        return CallAnswer(id: id, accept: false, reason: reason ?? .declined)
    }

    /// They answer our invite. (After crossed invites, a `busy` for the losing one finds us ringing and is ignored.)
    public mutating func received(_ answer: CallAnswer, now: Date = Date()) -> Effect {
        guard case .calling(let id, let video, _) = phase, answer.id == id else { return .none }
        if answer.accept {
            phase = .live(id: id, sendVideo: video, peerVideo: answer.video ?? true, since: now)
            return .start
        }
        phase = .idle
        return .declined(answer.reason)
    }

    /// Either side ends, or cancels an invite.
    public mutating func received(_ end: CallEnd) -> Effect {
        guard let current = id, end.id == current else { return .none }
        let wasLive = isLive
        phase = .idle
        return wasLive ? .stop(end.reason) : .declined(nil)
    }

    /// We end (or cancel our invite, or the session ends). Returns the message to send.
    public mutating func end(_ reason: CallEnd.Reason = .hungUp) -> CallEnd? {
        guard let current = id else { return nil }
        phase = .idle
        return CallEnd(id: current, reason: reason)
    }

    /// Call often (once a second). A ringing invite not answered in time is declined with `timeout`;
    /// our own invite not answered in time is cancelled.
    public mutating func tick(now: Date = Date()) -> Effect {
        switch phase {
        case .ringing(let id, _, _, let since) where now.timeIntervalSince(since) >= Self.ringTimeout:
            phase = .idle
            return .reply(CallAnswer(id: id, accept: false, reason: .timeout))
        case .calling(_, _, let since) where now.timeIntervalSince(since) >= Self.ringTimeout + 5:
            phase = .idle
            return .declined(.timeout)
        default:
            return .none
        }
    }

    /// Whether a frame of this type may be used now. Call media outside a live call is dropped.
    public func accepts(_ type: MessageType) -> Bool {
        switch type {
        case .callVideoFormat, .callVideoFrame, .callKeyframe, .callAudioFormat, .callAudioPacket, .callState: return isLive
        default: return true
        }
    }
}

/// The camera yields to the screen (docs/VIDEO-CALL.md, "Sharing one stream fairly"). While the screen's bitrate
/// controller is cutting, the camera halves its frame rate, then its bitrate, then pauses until 3 calm seconds.
public struct CameraBudget: Sendable, Equatable {
    public enum Step: Int, Sendable, Comparable {
        case full, halfRate, halfBitrate, paused
        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    public let fps: Int
    public let bitrate: Int
    public private(set) var step: Step = .full
    private var calmSince: Date?
    private var lastStepDown: Date?
    /// How long the screen must be calm before the camera steps back up.
    public static let calm: TimeInterval = 3
    /// How long between two steps down, so one bad second doesn't pause the camera at once.
    public static let stepDownGap: TimeInterval = 1

    public init(fps: Int = 24, bitrate: Int = 600_000) {
        self.fps = fps
        self.bitrate = bitrate
    }

    public var currentFPS: Int { step >= .halfRate ? max(fps / 2, 1) : fps }
    public var currentBitrate: Int { step >= .halfBitrate ? bitrate / 2 : bitrate }
    public var isPaused: Bool { step == .paused }

    /// Call about once a second with whether the screen is cutting (its skips above its `behind` share),
    /// or, in a terminal session or a call with no screen, whether the camera's own frames are backing up.
    /// Returns true when the step changed.
    @discardableResult
    public mutating func update(screenCutting: Bool, now: Date = Date()) -> Bool {
        let before = step
        if screenCutting {
            calmSince = nil
            if step < .paused, lastStepDown.map({ now.timeIntervalSince($0) >= Self.stepDownGap }) ?? true {
                step = Step(rawValue: step.rawValue + 1) ?? .paused
                lastStepDown = now
            }
        } else {
            if calmSince == nil { calmSince = now }
            if let c = calmSince, now.timeIntervalSince(c) >= Self.calm, step > .full {
                step = Step(rawValue: step.rawValue - 1) ?? .full
                calmSince = now
            }
        }
        return step != before
    }
}
