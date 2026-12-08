// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import XCTest
import PortholeCore
@testable import PortholeHostKit

final class CallHostTests: XCTestCase {
    private let info = SessionInfo(peerName: "Sample iPhone", via: .tailscale, deviceID: nil)

    func testTheLogKeepsWhoAndHowLongNeverContent() throws {
        let invite = CallInvite(video: true)
        XCTAssertEqual(AuditLog.line(for: .call(.ringing(invite), info)), "Sample iPhone asked for a video call")
        XCTAssertEqual(AuditLog.line(for: .call(.calling(video: false), info)), "This Mac asked Sample iPhone for a voice call")
        XCTAssertEqual(AuditLog.line(for: .call(.ended(.hungUp, byPeer: true, seconds: 42), info)),
                       "Call with Sample iPhone ended by Sample iPhone after 42s")
        XCTAssertEqual(AuditLog.line(for: .call(.declined(.busy), info)), "Call with Sample iPhone not answered (busy)")
        XCTAssertNil(AuditLog.line(for: .call(.peerState(CallState(id: invite.id, mic: false, camera: true)), info)))
        XCTAssertEqual(AuditLog.line(for: .callAutoAnswered(info, video: false)),
                       "Answered a call from Sample iPhone automatically (camera off)")
    }

    func testOnlyAHostWithAPersonTakesCalls() {
        let (_, b) = PipeStream.pair()
        let cli = Session(channel: MessageChannel(b), info: info, hostID: "h", hostName: "Mac", streamConfig: .init(),
                          peerAcceptsCalls: true)
        XCTAssertNil(cli.call, "the CLI never takes calls")
        let old = Session(channel: MessageChannel(b), info: info, hostID: "h", hostName: "Mac", streamConfig: .init(),
                          hostsCalls: true, peerAcceptsCalls: false)
        XCTAssertNil(old.call, "a device that didn't say acceptsCalls gets no call")
        let app = Session(channel: MessageChannel(b), info: info, hostID: "h", hostName: "Mac", streamConfig: .init(),
                          hostsCalls: true, peerAcceptsCalls: true)
        XCTAssertNotNil(app.call)
    }

    /// A screen session on this Mac (needs Screen Recording): the device invites, the Mac's link rings.
    func testACallRidesOnTheSession() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw XCTSkip("no Screen Recording permission") }
        let (a, b) = PipeStream.pair()
        let session = Session(channel: MessageChannel(b), info: info, hostID: "h", hostName: "Mac",
                              streamConfig: .init(maxWidth: 640, fps: 15, bitrate: 1_000_000), hostsCalls: true, peerAcceptsCalls: true)
        let rang = expectation(description: "rings")
        session.call?.onEvent = { e in if case .ringing = e { rang.fulfill() } }
        let run = Task { await session.run() }
        let client = MessageChannel(a)
        let ok = try await client.expect(.authOK, as: AuthOK.self, timeout: .seconds(20))
        XCTAssertEqual(ok.acceptsCalls, true)
        let invite = CallInvite(video: false)
        client.send(.callInvite, json: invite)
        await fulfillment(of: [rang], timeout: 10)
        session.call?.answer(accept: false)
        var answer: CallAnswer?
        let deadline = Date().addingTimeInterval(10)
        while answer == nil, Date() < deadline {
            let f = try await withTimeout(.seconds(10)) { try await client.nextFrame() }
            if f.type == .callAnswer { answer = try f.decodeJSON(CallAnswer.self) }
        }
        XCTAssertEqual(answer, CallAnswer(id: invite.id, accept: false, reason: .declined))
        client.close()
        await run.value
    }

    // MARK: Auto-answer (docs/VIDEO-CALL.md, "Auto-answer scope")

    func testAutoAnswerNeedsTheSwitchPremiumAPersonAndAnUnlockedMac() {
        let now = Date()
        let here = now.addingTimeInterval(-30)
        func decide(on: Bool = true, camera: Bool = false, premium: Bool = true, identified: Bool = true,
                    locked: Bool = false, last: Date? = nil) -> CallPolicy.Decision {
            CallPolicy.decide(switchOn: on, camera: camera, peerPremium: premium, identified: identified,
                              locked: locked, lastLocalInput: last ?? here, now: now)
        }
        XCTAssertEqual(decide(), .answer(camera: false))
        XCTAssertEqual(decide(camera: true), .answer(camera: true))
        XCTAssertEqual(decide(on: false), .ring, "off by default: it rings")
        XCTAssertEqual(decide(premium: false), .ring, "a device without Premium rings")
        XCTAssertEqual(decide(identified: false), .ring, "a device known only by its name rings")
        XCTAssertEqual(decide(last: now.addingTimeInterval(-CallPolicy.presence - 1)), .ring, "nobody at the Mac: it rings")
        XCTAssertEqual(decide(last: .distantPast), .ring)
        XCTAssertEqual(decide(locked: true), .unavailable, "a locked Mac never answers, and never rings")
        XCTAssertEqual(decide(on: false, locked: true), .unavailable)
    }

    func testTheSwitchIsOffByDefaultAndStaysOffForUnidentifiedDevices() throws {
        let data = #"{"id":"name:Sample iPad","name":"Sample iPad","allowedAt":0}"#.data(using: .utf8)!
        let named = try JSONDecoder().decode(TailnetDevice.self, from: data)
        XCTAssertNil(named.autoAnswer)
        XCTAssertFalse(named.canAutoAnswer)
    }

    /// An install ID is only what the device says about itself: auto-answer also needs the login whois saw when it
    /// was allowed, and the same login on this connection.
    func testATailnetDeviceNeedsItsWhoisLogin() {
        let id = InstallID.from(publicKey: "sample key")
        var device = TailnetDevice(id: id, name: "Sample iPhone", login: nil, allowedAt: Date())
        XCTAssertFalse(device.canAutoAnswer, "no whois (App Store build): never")
        XCTAssertFalse(device.autoAnswers(whoisLogin: nil))
        XCTAssertFalse(device.autoAnswers(whoisLogin: "them@example.com"))
        device.login = "you@example.com"
        XCTAssertTrue(device.canAutoAnswer)
        XCTAssertTrue(device.autoAnswers(whoisLogin: "You@example.com"))
        XCTAssertFalse(device.autoAnswers(whoisLogin: "them@example.com"), "another tailnet user with the same ID")
        XCTAssertFalse(device.autoAnswers(whoisLogin: nil), "this connection's whois failed")
    }
}
