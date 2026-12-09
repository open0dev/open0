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
}
