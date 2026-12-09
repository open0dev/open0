// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import PortholeCore

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

private func until(_ seconds: Double, _ body: () -> Bool) async -> Bool {
    for _ in 0..<Int(seconds * 20) { if body() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
    return body()
}

private final class Rig {
    let host: HelpHost
    let invite = Box<HelpInvite?>(nil), code = Box(""), name = Box(""), ended = Box(""), viewing = Box(false)
    init(lifetime: TimeInterval = HelpInvite.lifetime, acceptsCalls: Bool = false) {
        host = HelpHost(deviceName: "Test phone", lifetime: lifetime, acceptsCalls: acceptsCalls)
        host.onEvent = { [invite, code, name, ended, viewing] e in
            switch e {
            case .waiting(let i, _): invite.value = i
            case .asking(let n, let c): name.value = n; code.value = c
            case .viewing: viewing.value = true
            case .ended(let r): ended.value = r
            }
        }
    }
}

private func refused(_ invite: HelpInvite) async -> Bool {
    do { let c = try await HelpClient.connect(invite, name: "x"); c.close(); return false } catch { return "\(error)".contains("refused") }
}


final class HelpTests: XCTestCase {
    func testLink() {
        let i = HelpInvite(address: "abc", token: Data(repeating: 7, count: 24))
        XCTAssertEqual(HelpInvite(text: " \(i.text)\n"), i)
        XCTAssertNil(HelpInvite(text: "porthole://help?i=nope"))
        XCTAssertNil(HelpInvite(text: HelpInvite(address: "abc", token: Data(count: 3)).text))
        XCTAssertNil(PairingInvite(string: i.text), "a help link must never pair")
        XCTAssertNotNil(URL(string: i.text))
    }

    func testLayout() {
        // An iPhone Duo's inner screen: portrait picture inside a 16:9 frame, held sideways.
        let l = VideoLayout(orientation: 6, rect: CGRect(x: 580, y: 0, width: 760, height: 1080), frameWidth: 1920, frameHeight: 1080)
        XCTAssertEqual(l.turns, 1)
        XCTAssertEqual(l.uprightSize(CGSize(width: 1920, height: 1080)), CGSize(width: 1080, height: 760))
        XCTAssertEqual(VideoLayout(orientation: 8, rect: nil, frameWidth: 10, frameHeight: 10).turns, 3)
        XCTAssertEqual(VideoLayout(orientation: nil, rect: CGRect(x: 0, y: 0, width: 9000, height: 5), frameWidth: 100, frameHeight: 100), .full)
        XCTAssertFalse(VideoLayout(turns: 9, x: 0, y: 0, width: 1, height: 1).isValid)
    }

    func testCodeDependsOnBothSides() {
        let t = Data(count: 24), a = Data(repeating: 1, count: 32), b = Data(repeating: 2, count: 32)
        XCTAssertEqual(HelpCode.digits(token: t, helper: a, phone: b).count, 4)
        XCTAssertNotEqual(HelpCode.digits(token: t, helper: a, phone: b), HelpCode.digits(token: t, helper: b, phone: a))
        XCTAssertEqual(HelpCode.safeName("\u{202E}\n"), "Someone")
        XCTAssertEqual(HelpCode.safeName(String(repeating: "a", count: 99)).count, 40)
    }

    /// Calls in Get Help (docs/VIDEO-CALL.md): only when both sides take calls, only after Allow, and still nothing else.
    func testCallsOnlyWhenBothSidesTakeThemAndOnlyAfterAllow() async throws {
        for (phone, helper) in [(true, true), (true, false), (false, true)] {
            let rig = Rig(acceptsCalls: phone)
            let invite = HelpInvite(address: "test", token: SessionAuth.randomBytes(24))
            rig.host.startForTesting(invite)
            let rang = Box(false), linked = Box(false)
            rig.host.onCall = { link in
                linked.value = true
                link.onEvent = { if case .ringing = $0 { rang.value = true } }
            }
            let (a, b) = PipeStream.pair()
            let served = Task { await rig.host.handle(MessageChannel(b, maxFrame: Wire.maxUnknownPeerFrame)) }
            let channel = MessageChannel(a)
            let nonce = SessionAuth.randomBytes(32)
            channel.send(.pairRequest, json: HelpRequest(token: invite.token, name: "Sample Helper", commitment: HelpCode.commitment(nonce),
                                                         acceptsCalls: helper ? true : nil))
            _ = try await channel.expect(.challenge, as: Challenge.self, timeout: .seconds(5))
            channel.send(.auth, json: HelpReveal(nonce: nonce))
            let ok1 = await until(5) { !rig.code.value.isEmpty }; XCTAssertTrue(ok1)
            rig.host.allow()
            let started = try await channel.expect(.authOK, as: HelpStarted.self, timeout: .seconds(5))
            XCTAssertEqual(started.acceptsCalls == true, phone && helper)
            XCTAssertEqual(linked.value, phone && helper)
            channel.send(.callInvite, json: CallInvite(video: false))
            if phone && helper {
                let ok2 = await until(5) { rang.value }; XCTAssertTrue(ok2, "the phone rings")
                XCTAssertTrue(rig.ended.value.isEmpty)
                channel.send(.input, json: InputEvent.text("hi"))
            }
            let ok3 = await until(5) { !rig.ended.value.isEmpty }; XCTAssertTrue(ok3, "anything else still ends the session")
            channel.close()
            await served.value
        }
    }

    func testOlderHelpersAndPhonesSayNothingAboutCalls() throws {
        let old = #"{"minutes":60}"#.data(using: .utf8)!
        XCTAssertNil(try JSONDecoder().decode(HelpStarted.self, from: old).acceptsCalls)
        let request = #"{"token":"","name":"x","commitment":""}"#.data(using: .utf8)!
        XCTAssertNil(try JSONDecoder().decode(HelpRequest.self, from: request).acceptsCalls)
    }

    /// Both ends over a real Tailcat connection: `PORTHOLE_NETWORK_TESTS=1 swift test --filter HelpTests`.
    func testSessionOverTailcat() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PORTHOLE_NETWORK_TESTS"] == "1")
        func check(_ ok: Bool, _ what: String) { XCTAssertTrue(ok, what) }
        // 1. The whole flow
        let rig = Rig()
        try await rig.host.start()
        let invite = rig.invite.value!
        check(HelpInvite(text: invite.text) == invite, "link survives copy and paste")
        check(HelpInvite(text: "porthole://help?i=nope") == nil, "a broken link is rejected")
        check(await refused(HelpInvite(address: invite.address, token: Data(count: 24))), "a wrong token is refused")
        check(rig.code.value.isEmpty, "a wrong token doesn't bother the person")

        let helper = try await HelpClient.connect(invite, name: "Dana\u{202E}\n")
        check(await until(5) { !rig.code.value.isEmpty }, "the phone asks")
        check(rig.code.value == helper.code && helper.code.count == 4, "both sides show the same 4-digit code")
        check(rig.name.value == "Dana", "odd characters are stripped from the helper's name")
        check(await refused(invite), "the link works only once")

        let frames = Box(0), keys = Box(0), bytes = Box(0), started = Box(false), format = Box<VideoFormat?>(nil), early = Box(false), bye = Box("")
        let reader = Task {
            while let f = try? await helper.channel.nextFrame() {
                switch f.type {
                case .authOK: started.value = true
                case .videoFormat: if !started.value { early.value = true }; format.value = try? VideoFormat(decoding: f.payload)
                case .videoFrame:
                    if !started.value { early.value = true }
                    if let v = try? VideoFrame(decoding: f.payload) { frames.value += 1; bytes.value += v.sample.count; if v.isKeyframe { keys.value += 1 } }
                case .refused: bye.value = (try? f.decodeJSON(Refused.self).reason) ?? ""
                default: break
                }
            }
        }
        let encoder = FrameEncoder()
        encoder.onFormat = { rig.host.send($0) }
        encoder.onFrame = { rig.host.send($0) }
        encoder.shouldEncode = { rig.host.canSend }
        rig.host.onKeyframeRequest = { encoder.requestKeyframe() }
        encoder.start()
        let picture = Box(TestPicture()), running = Box(true)
        let feeder = DispatchSource.makeTimerSource(queue: encoder.queue)
        feeder.schedule(deadline: .now(), repeating: .milliseconds(16))
        feeder.setEventHandler { if running.value, let p = picture.value.next() { encoder.submit(p) } }
        feeder.resume()
        try? await Task.sleep(for: .seconds(1))
        check(frames.value == 0 && format.value == nil, "nothing is sent before Allow")
        rig.host.allow()
        check(await until(5) { frames.value > 5 }, "video arrives after Allow")
        let t0 = frames.value, b0 = bytes.value
        try? await Task.sleep(for: .seconds(5))
        let fps = Double(frames.value - t0) / 5
        print(String(format: "      %.1f fps, %.2f Mbps", fps, Double(bytes.value - b0) * 8 / 5 / 1_000_000))
        check(fps > 20, "30 fps stream holds")
        check(!early.value && format.value?.width == 720, "the format is right, and nothing came before the start message")
        running.value = false
        try? await Task.sleep(for: .milliseconds(500))
        let k0 = keys.value
        helper.channel.send(.requestKeyframe)
        check(await until(3) { keys.value > k0 }, "a keyframe can be asked for while the screen is still")
        picture.value = TestPicture(width: 1560, height: 720)
        running.value = true
        check(await until(3) { format.value?.width == 1560 }, "turning the phone sends a new format")

        // 2. View-only
        helper.channel.send(.input, json: InputEvent.text("hi"))
        check(await until(5) { !rig.ended.value.isEmpty }, "sending input ends the session")
        check(await until(5) { !bye.value.isEmpty }, "the helper is told it ended")
        feeder.cancel(); encoder.stop(); reader.cancel(); helper.close()

        // 3. Stop closes the address
        try? await Task.sleep(for: .seconds(1))
        let late = try? await HelpClient.connect(invite, name: "late")
        check(late == nil, "after Stop nobody can connect")

        // 4. A link nobody uses
        let short = Rig(lifetime: 1)
        try await short.host.start()
        check(await until(4) { short.ended.value == "The link expired." }, "an unused link expires")

        // 5. Stop while being asked
        let decline = Rig()
        try await decline.host.start()
        let d = try await HelpClient.connect(decline.invite.value!, name: "Sam")
        _ = await until(5) { !decline.code.value.isEmpty }
        decline.host.end("Declined.")
        do { _ = try await d.channel.expect(.authOK, as: HelpStarted.self, timeout: .seconds(5)); check(false, "decline") }
        catch { check("\(error)".contains("Declined"), "decline reaches the helper") }
        d.close()
        decline.host.allow()
        check(!decline.viewing.value, "allowing after the end does nothing")
    }

    /// The helper for trying the phone app by hand: `PORTHOLE_HELP_LINK=… swift test --filter testActAsHelper`.
    func testActAsHelper() async throws {
        guard let text = ProcessInfo.processInfo.environment["PORTHOLE_HELP_LINK"] else { throw XCTSkip("no link") }
        let c = try await HelpClient.connect(XCTUnwrap(HelpInvite(text: text)), name: "Dana")
        print("code \(c.code)")
        var n = 0
        while let f = try? await c.channel.nextFrame() {
            if f.type == .videoFrame { n += 1 }
            if f.type == .refused { print("ended: \(try f.decodeJSON(Refused.self).reason)") }
        }
        print("frames \(n)")
        XCTAssertGreaterThan(n, 0)
    }
}
