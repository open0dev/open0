// SPDX-License-Identifier: Apache-2.0
// One-time, view-only help session (showing an iPhone's screen to someone helping). The phone hosts a throwaway Tailcat
// server; the link carries its address and a single-use token. Nothing is paired.

import CryptoKit
import Foundation
import TailcatKit

public struct HelpInvite: Codable, Equatable, Sendable {
    public static let prefix = "porthole://help?i="
    public static let port: UInt16 = 7311
    public static let lifetime: TimeInterval = 10 * 60

    public var address: String
    public var token: Data

    public var text: String { Self.prefix + ((try? JSONEncoder().encode(self)) ?? Data()).base64URLEncoded() }

    public init(address: String, token: Data) {
        self.address = address
        self.token = token
    }

    public init?(text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(Self.prefix), let data = Data(base64URLEncoded: String(t.dropFirst(Self.prefix.count))),
              let invite = try? JSONDecoder().decode(HelpInvite.self, from: data), invite.token.count == 24 else { return nil }
        self = invite
    }
}

/// The helper commits to a nonce before seeing the phone's, so neither side can
/// choose the 4-digit code both people compare.
public struct HelpRequest: Codable, Sendable {
    var token: Data; var name: String; var commitment: Data
    /// The helper puts `fragment` pieces back together, so the phone may split its keyframes.
    var acceptsFragments: Bool?
    /// The helper can take calls (docs/VIDEO-CALL.md, "Get Help"). Nil from older helpers.
    var acceptsCalls: Bool?
}
public struct HelpReveal: Codable, Sendable { var nonce: Data }
public struct HelpStarted: Codable, Sendable {
    public var minutes: Int
    /// The phone puts `fragment` pieces back together.
    public var acceptsFragments: Bool?
    /// Both sides take calls: the call messages, and only those, are allowed besides ping and requestKeyframe.
    public var acceptsCalls: Bool?
}

/// Where the screen is inside the video, and how to turn it. The helper applies both,
/// so the phone does no extra work (and needs no GPU in the background).
public struct VideoLayout: Codable, Equatable, Sendable {
    /// Quarter turns clockwise to make it upright, 0…3.
    public var turns: Int
    /// The picture inside the frame, 0…1 from the top left.
    public var x, y, width, height: Double

    public static let full = VideoLayout(turns: 0, x: 0, y: 0, width: 1, height: 1)

    public init(turns: Int, x: Double, y: Double, width: Double, height: Double) {
        self.turns = turns
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// `orientation` is a CGImagePropertyOrientation value; `rect` is in pixels. Anything odd means the whole frame.
    public init(orientation: Int?, rect: CGRect?, frameWidth: Int, frameHeight: Int) {
        let turns: Int
        switch orientation ?? 1 {
        case 3, 4: turns = 2
        case 5, 6: turns = 1
        case 7, 8: turns = 3
        default: turns = 0
        }
        self = .full
        self.turns = turns
        guard let rect, frameWidth > 0, frameHeight > 0 else { return }
        let l = VideoLayout(turns: turns, x: rect.minX / Double(frameWidth), y: rect.minY / Double(frameHeight),
                            width: rect.width / Double(frameWidth), height: rect.height / Double(frameHeight))
        if l.isValid { self = l }
    }

    public var isValid: Bool {
        (0...3).contains(turns) && x >= 0 && y >= 0 && width > 0.1 && height > 0.1 && x + width <= 1.01 && y + height <= 1.01
    }

    /// Size of the upright picture for a frame of this size.
    public func uprightSize(_ frame: CGSize) -> CGSize {
        let w = frame.width * width, h = frame.height * height
        return turns % 2 == 0 ? CGSize(width: w, height: h) : CGSize(width: h, height: w)
    }
}

public enum HelpCode {
    public static func commitment(_ nonce: Data) -> Data { Data(SHA256.hash(data: nonce)) }

    public static func digits(token: Data, helper: Data, phone: Data) -> String {
        let mac = Data(HMAC<SHA256>.authenticationCode(for: Data("porthole-help-v1".utf8) + helper + phone,
                                                       using: SymmetricKey(data: token)))
        let n = mac.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%04d", Int(n % 10_000))
    }

    /// Shown to the person being helped, so no control characters or tricks with direction.
    public static func safeName(_ s: String) -> String {
        let ok = s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || " -_.'’".unicodeScalars.contains($0) }
        let name = String(String.UnicodeScalarView(ok)).trimmingCharacters(in: .whitespaces).prefix(40)
        return name.isEmpty ? "Someone" : String(name)
    }
}

/// The phone's side of one help session.
public final class HelpHost: @unchecked Sendable {
    public enum Event: Sendable {
        case waiting(HelpInvite, expires: Date)
        case asking(name: String, code: String)
        case viewing(name: String, until: Date)
        case ended(String)
    }

    public var onEvent: (@Sendable (Event) -> Void)?
    public var onKeyframeRequest: (@Sendable () -> Void)?
    /// The session's call, once sharing starts and both sides take calls. Set its handlers here: an invite can come
    /// right after.
    public var onCall: (@Sendable (CallLink) -> Void)?

    public static let sessionMinutes = 60

    private let deviceName: String
    private let lifetime: TimeInterval
    private let acceptsCalls: Bool
    private var helperAcceptsCalls = false
    private var call: CallLink?
    private let lock = NSLock()
    private var server: TailcatServer?
    private var invite: HelpInvite?
    private var tokenUsed = false
    private var open = 0
    private var ended = false
    private var asking: (channel: MessageChannel, name: String)?
    private var viewer: MessageChannel?
    private var viewerName = ""
    private var layout: VideoLayout?
    private var helperAcceptsFragments = false
    private var expiry: Task<Void, Never>?

    /// `acceptsCalls`: this app can take calls (not the CLI or tests that don't ask for it).
    public init(deviceName: String, lifetime: TimeInterval = HelpInvite.lifetime, acceptsCalls: Bool = false) {
        self.deviceName = deviceName
        self.lifetime = lifetime
        self.acceptsCalls = acceptsCalls
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    public func start() async throws {
        let s = try TailcatServer()
        let listener = try await s.listen(on: HelpInvite.port)
        let address = try await s.start()
        let invite = HelpInvite(address: address.rawValue, token: SessionAuth.randomBytes(24))
        let gone = locked { () -> Bool in
            if !ended { server = s; self.invite = invite }
            return ended
        }
        if gone { await s.close(); return }

        Task { [weak self] in
            for try await conn in listener.connections {
                guard let self else { return }
                let channel = MessageChannel(TailcatStream(conn, owner: s), maxFrame: Wire.maxUnknownPeerFrame)
                let full = self.locked { () -> Bool in
                    if self.open >= 8 { return true }
                    self.open += 1
                    return false
                }
                if full { channel.close(); continue }
                Task {
                    await self.handle(channel)
                    self.locked { self.open -= 1 }
                }
            }
        }
        schedule(after: lifetime, "The link expired.") { [weak self] in self?.locked { self?.tokenUsed == false } ?? false }
        onEvent?(.waiting(invite, expires: Date().addingTimeInterval(lifetime)))
    }

    private func schedule(after seconds: TimeInterval, _ reason: String, if condition: @escaping @Sendable () -> Bool) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, condition() { self?.end(reason) }
        }
    }

    /// Tests: take connections over another stream, with this invite, without a Tailcat server.
    func startForTesting(_ invite: HelpInvite) { locked { self.invite = invite } }

    func handle(_ channel: MessageChannel) async {
        do {
            let request = try await channel.expect(.pairRequest, as: HelpRequest.self, timeout: .seconds(10))
            let accepted = locked { () -> Data? in
                guard let invite, !tokenUsed, !ended,
                      SessionAuth.constantTimeEqual(request.token, invite.token),
                      request.commitment.count == 32 else { return nil }
                tokenUsed = true          // single use, whatever happens next
                return invite.token
            }
            guard let token = accepted else {
                channel.send(.refused, json: Refused(reason: "This link was already used or isn't valid."))
                channel.close()
                return
            }
            // From here a failure ends the whole attempt: a new link is needed.
            do {
                let nonce = SessionAuth.randomBytes(32)
                channel.send(.challenge, json: Challenge(hostName: deviceName, nonce: nonce))
                let reveal = try await channel.expect(.auth, as: HelpReveal.self, timeout: .seconds(10))
                guard HelpCode.commitment(reveal.nonce) == request.commitment else { throw WireError.unexpected("bad code") }
                let name = HelpCode.safeName(request.name)
                let code = HelpCode.digits(token: token, helper: reveal.nonce, phone: nonce)
                let stopped = locked { () -> Bool in
                    if !ended { asking = (channel, name) }
                    return ended
                }
                if stopped { channel.close(); return }
                locked { helperAcceptsFragments = request.acceptsFragments == true }
                locked { helperAcceptsCalls = request.acceptsCalls == true }
                // Nobody answered: don't leave the request open.
                schedule(after: 120, "No answer in time.") { [weak self] in self?.locked { self?.viewer == nil } ?? false }
                onEvent?(.asking(name: name, code: code))
                try await readWhileOpen(channel)
            } catch {
                end("The helper disconnected.")
            }
        } catch {
            channel.close()               // never proved it has the link
        }
    }

    /// View-only: the helper may ping and ask for a keyframe, and use the call messages once sharing started and both
    /// sides take calls. Anything else ends the session.
    private func readWhileOpen(_ channel: MessageChannel) async throws {
        while true {
            let frame = try await channel.nextFrame()
            switch frame.type {
            case .ping: channel.pong(frame)
            case .requestKeyframe where locked({ viewer === channel }): onKeyframeRequest?()
            default:
                let call = locked { viewer === channel ? self.call : nil }
                guard let call, call.handle(frame) else { throw WireError.unexpected("not allowed in a view-only session") }
            }
        }
    }

    /// Call after the person taps Allow *and* the screen picker returned.
    public func allow() {
        let name = locked { () -> String? in
            guard let a = asking, !ended, viewer == nil else { return nil }
            viewer = a.channel
            viewerName = a.name
            return a.name
        }
        guard let name, let channel = locked({ viewer }) else { return }
        let seconds = TimeInterval(Self.sessionMinutes * 60)
        schedule(after: seconds, "Sharing stops after \(Self.sessionMinutes) minutes.") { true }
        if locked({ helperAcceptsFragments }) { channel.enableFragments() }
        let calls = acceptsCalls && locked({ helperAcceptsCalls })
        if calls {
            // The helper is now known (codes matched, Allow tapped): a camera keyframe may pass the unknown-peer limit.
            channel.allowLargeFrames()
            let link = CallLink(channel: channel, peerAccepts: true)
            locked { call = link }
            onCall?(link)
        }
        channel.send(.authOK, json: HelpStarted(minutes: Self.sessionMinutes, acceptsFragments: true, acceptsCalls: calls ? true : nil))
        if let layout = locked({ layout }) { channel.send(.videoLayout, json: layout) }
        onEvent?(.viewing(name: name, until: Date().addingTimeInterval(seconds)))
    }

    public var canSend: Bool { locked { viewer }.map { $0.pendingDroppable < 2 } ?? false }
    public func send(_ layout: VideoLayout) {
        locked { self.layout = layout; return viewer }?.send(.videoLayout, json: layout)
    }
    public func send(_ format: VideoFormat) { locked { viewer }?.send(.videoFormat, format.encoded()) }
    public func send(_ frame: VideoFrame) {
        // Never drop an encoded frame; `canSend` stops new ones being encoded.
        locked { viewer }?.send(.videoFrame, frame.encoded(), droppable: true, maxPending: .max)
    }

    public func end(_ reason: String) {
        let first = locked { () -> Bool in
            defer { ended = true }
            return !ended
        }
        guard first else { return }
        let (s, channel, call) = locked { (server, viewer ?? asking?.channel, self.call) }
        expiry?.cancel()
        call?.close()
        channel?.send(.refused, json: Refused(reason: reason))
        channel?.close()
        onEvent?(.ended(reason))
        Task {
            try? await Task.sleep(for: .milliseconds(300))   // let the reason out
            await s?.close()
        }
    }
}

/// The helper's side.
public final class HelpClient: @unchecked Sendable {
    let client: TailcatClient
    public let channel: MessageChannel
    public let phoneName: String
    public let code: String

    private init(client: TailcatClient, channel: MessageChannel, phoneName: String, code: String) {
        self.client = client
        self.channel = channel
        self.phoneName = phoneName
        self.code = code
    }

    /// `acceptsCalls`: the helper's app can take calls; the phone says in `HelpStarted` whether the session has them.
    public static func connect(_ invite: HelpInvite, name: String, acceptsCalls: Bool = false) async throws -> HelpClient {
        guard let address = TailcatAddress(rawValue: invite.address) else { throw WireError.unexpected("bad link") }
        let client = try TailcatClient(address: address, identity: Identity.generate())   // thrown away afterwards
        do {
            let conn = try await client.connect(port: HelpInvite.port, timeout: .seconds(20))
            let channel = MessageChannel(TailcatStream(conn, owner: client))
            let nonce = SessionAuth.randomBytes(32)
            channel.send(.pairRequest, json: HelpRequest(token: invite.token, name: name, commitment: HelpCode.commitment(nonce),
                                                       acceptsFragments: true,
                                                       acceptsCalls: acceptsCalls ? true : nil))
            let challenge = try await channel.expect(.challenge, as: Challenge.self)
            channel.send(.auth, json: HelpReveal(nonce: nonce))
            return HelpClient(client: client, channel: channel, phoneName: HelpCode.safeName(challenge.hostName),
                              code: HelpCode.digits(token: invite.token, helper: nonce, phone: challenge.nonce))
        } catch {
            await client.close()
            throw error
        }
    }

    public func close() {
        channel.close()
        Task { await client.close() }
    }
}
