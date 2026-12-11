// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import PortholeCore

final class WireTests: XCTestCase {
    func testRoundTripAcrossArbitraryChunking() throws {
        let frames: [(MessageType, Data)] = [
            (.ping, Data("{\"t\":1}".utf8)),
            (.requestKeyframe, Data()),
            (.videoFrame, Data((0..<70_000).map { UInt8($0 & 0xff) })),
        ]
        var stream = Data()
        for (t, p) in frames { stream.append(Wire.encode(t, p)) }

        for chunkSize in [1, 3, 7, 4096, stream.count] {
            var decoder = FrameDecoder()
            var out: [Frame] = []
            var i = 0
            while i < stream.count {
                let end = min(i + chunkSize, stream.count)
                decoder.append(stream.subdata(in: i..<end))
                while let f = try decoder.next() { out.append(f) }
                i = end
            }
            XCTAssertEqual(out.map(\.type), frames.map(\.0), "chunk \(chunkSize)")
            XCTAssertEqual(out.map(\.payload), frames.map(\.1), "chunk \(chunkSize)")
        }
    }

    func testRejectsOversizedFrame() {
        var decoder = FrameDecoder()
        decoder.append(Data([0x7f, 0xff, 0xff, 0xff, 1]))
        XCTAssertThrowsError(try decoder.next())
    }

    func testSkipsUnknownTypes() throws {
        var decoder = FrameDecoder()
        var d = Data([0, 0, 0, 2, 200, 9])          // unknown type 200
        d.append(Wire.encode(.pong, Data("x".utf8)))
        decoder.append(d)
        XCTAssertEqual(try decoder.next()?.type, .pong)
    }
}

final class VideoTests: XCTestCase {
    func testFormatRoundTrip() throws {
        let f = VideoFormat(codec: .hevc, width: 2880, height: 1864,
                            parameterSets: [Data([1, 2, 3]), Data([4]), Data(repeating: 9, count: 300)])
        XCTAssertEqual(try VideoFormat(decoding: f.encoded()), f)
    }

    func testFrameRoundTrip() throws {
        let f = VideoFrame(ptsMicros: 123_456_789, isKeyframe: true, sample: Data([0, 0, 0, 1, 0x26]))
        let g = try VideoFrame(decoding: f.encoded())
        XCTAssertEqual(g.ptsMicros, f.ptsMicros)
        XCTAssertEqual(g.isKeyframe, true)
        XCTAssertEqual(g.sample, f.sample)
    }
}

final class PairingTests: XCTestCase {
    func testInviteRoundTrip() {
        let invite = PairingInvite(hostName: "Example Studio", port: 7300, token: SessionAuth.randomBytes(),
                                   pairingTailcatAddress: "tcABCdef_123", tailscaleEndpoint: "studio.example.ts.net:7300")
        XCTAssertEqual(PairingInvite(url: invite.url), invite)
        XCTAssertEqual(PairingInvite(string: " \(invite.url.absoluteString)\n"), invite)
    }

    func testInviteRequiresARoute() {
        XCTAssertNil(PairingInvite(string: "porthole://pair?v=1&name=x&port=7300&t=" + String(repeating: "A", count: 22)))
    }

    func testTailscaleLinkNeedsNoToken() {
        let invite = PairingInvite(hostName: "Studio", port: 7300, token: nil,
                                   pairingTailcatAddress: nil, tailscaleEndpoint: "studio:7300")
        let parsed = PairingInvite(url: invite.url)
        XCTAssertEqual(parsed, invite)
        XCTAssertEqual(parsed?.isTailcatPairing, false)
    }

    func testTailcatLinkRequiresToken() {
        XCTAssertNil(PairingInvite(string: "porthole://pair?v=1&name=x&port=7300&tc=tcABC"))
    }

    func testSessionMAC() {
        let secret = SessionAuth.randomBytes(), nonce = SessionAuth.randomBytes()
        let mac = SessionAuth.mac(secret: secret, nonce: nonce)
        XCTAssertTrue(SessionAuth.verify(mac: mac, secret: secret, nonce: nonce))
        XCTAssertFalse(SessionAuth.verify(mac: mac, secret: secret, nonce: SessionAuth.randomBytes()))
        XCTAssertFalse(SessionAuth.verify(mac: mac, secret: SessionAuth.randomBytes(), nonce: nonce))
    }

    func testInputEventCodable() throws {
        let events: [InputEvent] = [.pointerMove(x: 0.5, y: 0.25), .button(.right, down: true, clickCount: 2),
                                    .scroll(dx: 0, dy: -12.5, phase: .changed), .key(hidUsage: 0x04, down: true),
                                    .text("שלום"), .releaseAll]
        for e in events {
            XCTAssertEqual(try JSONDecoder().decode(InputEvent.self, from: JSONEncoder().encode(e)), e)
        }
    }
}

final class MiscTests: XCTestCase {
    func testAuthOKFromOlderHostHasNoRevokeDays() throws {
        let old = #"{"hostID":"h","hostName":"Studio","via":"tailcat","displays":[]}"#
        XCTAssertNil(try JSONDecoder().decode(AuthOK.self, from: Data(old.utf8)).autoRevokeDays)
        let new = AuthOK(hostID: "h", hostName: "Studio", via: .tailcat, peerDescription: nil, displays: [], autoRevokeDays: 30)
        XCTAssertEqual(try JSONDecoder().decode(AuthOK.self, from: JSONEncoder().encode(new)).autoRevokeDays, 30)
    }

    func testBackendAcceptsOnlyBareHosts() {
        XCTAssertEqual(Backend(host: "push.example.com")?.base.absoluteString, "https://push.example.com")
        for bad in [nil, "", "localhost", "https://example.com", "example.com/x", "a@example.com", "example.com:80",
                    "$(PORTHOLE_BACKEND_HOST)", "example.com\n"] as [String?] {
            XCTAssertNil(Backend(host: bad), bad ?? "nil")
        }
        XCTAssertNil(Backend.current)
    }

    func testFlagsAndPushGrant() {
        XCTAssertEqual(FeatureFlags.parse(Data(#"{"off":["push"]}"#.utf8)), ["push"])
        XCTAssertNil(FeatureFlags.parse(Data(#"{"on":["access"]}"#.utf8)))
        XCTAssertTrue(FeatureFlags.isOn(.push))
        XCTAssertTrue(PushGrant(id: UUID().uuidString, token: String(repeating: "a", count: 43)).isValid)
        XCTAssertFalse(PushGrant(id: "x", token: String(repeating: "a", count: 43)).isValid)
        XCTAssertFalse(PushGrant(id: UUID().uuidString, token: "a\r\nHeader: x").isValid)
    }

    func testTailnetRange() {
        XCTAssertTrue(TailscaleInterface.isTailnet(0x6440_0001))   // 100.64.0.1
        XCTAssertTrue(TailscaleInterface.isTailnet(0x647F_FFFF))   // 100.127.255.255
        XCTAssertFalse(TailscaleInterface.isTailnet(0x6480_0000))  // 100.128.0.0
        XCTAssertFalse(TailscaleInterface.isTailnet(0xC0A8_0001))  // 192.168.0.1
    }

    func testQualityAdvisor() {
        var t: TimeInterval = 100
        func feed(_ a: inout QualityAdvisor, _ ms: Int, _ n: Int, _ level: QualityLevel) {
            for _ in 0..<n { t += 1; a.add(ms, level: level, now: t) }
        }
        var a = QualityAdvisor()
        feed(&a, 300, 7, .high); XCTAssertNil(a.suggestion)
        feed(&a, 300, 1, .high); XCTAssertEqual(a.suggestion, .balanced)
        feed(&a, 40, 10, .high); XCTAssertNil(a.suggestion)                 // recovered by itself

        feed(&a, 300, 8, .high)
        a.changed(from: .high, to: .balanced, now: t)
        feed(&a, 40, 30, .balanced); XCTAssertEqual(a.suggestion, .high)
        a.changed(from: .balanced, to: .high, now: t)
        feed(&a, 300, 14, .high); XCTAssertEqual(a.suggestion, .balanced)   // raising was too much
        a.changed(from: .high, to: .balanced, now: t)
        feed(&a, 40, 100, .balanced); XCTAssertNil(a.suggestion)            // so it doesn't flip back

        a = QualityAdvisor()                                                // far away: lowering can't help
        feed(&a, 200, 8, .high); XCTAssertEqual(a.suggestion, .balanced)
        a.changed(from: .high, to: .balanced, now: t)
        feed(&a, 200, 40, .balanced); XCTAssertNil(a.suggestion)
        feed(&a, 500, 8, .balanced); XCTAssertEqual(a.suggestion, .low)

        a = QualityAdvisor()
        feed(&a, 300, 8, .high)
        a.dismissed(level: .high, now: t)
        feed(&a, 300, 290, .high); XCTAssertNil(a.suggestion)
        feed(&a, 300, 10, .high); XCTAssertEqual(a.suggestion, .balanced)
        feed(&a, 300, 30, .low); XCTAssertNil(a.suggestion)                 // nothing below low
        feed(&a, 40, 30, .high); XCTAssertNil(a.suggestion)                 // nothing above high
    }

    func testLockPolicy() throws {
        var p = LockPolicy()
        XCTAssertFalse(p.needsUnlock(since: nil, now: 100))             // off
        p.on = true
        XCTAssertTrue(p.needsUnlock(since: nil, now: 100))              // just started
        XCTAssertTrue(p.needsUnlock(since: 100, now: 100))              // every time
        p.graceSeconds = 60
        XCTAssertFalse(p.needsUnlock(since: 100, now: 159))
        XCTAssertTrue(p.needsUnlock(since: 100, now: 160))
        XCTAssertTrue(p.needsUnlock(since: 100, now: 99))               // restarted
        p.graceSeconds = -5
        XCTAssertTrue(p.needsUnlock(since: 100, now: 100))
        XCTAssertFalse(try JSONDecoder().decode(LockPolicy.self, from: Data("{}".utf8)).on)
        XCTAssertEqual(try JSONDecoder().decode(LockPolicy.self, from: JSONEncoder().encode(p)), p)
    }

    func testKeyMap() {
        XCTAssertEqual(KeyMap.macKeyCode(forHIDUsage: 0x04), 0x00)   // a
        XCTAssertEqual(KeyMap.macKeyCode(forHIDUsage: 0x1D), 0x06)   // z
        XCTAssertEqual(KeyMap.macKeyCode(forHIDUsage: 0x28), 0x24)   // return
        XCTAssertEqual(KeyMap.macKeyCode(forHIDUsage: 0xE3), 0x37)   // left command
        XCTAssertTrue(KeyMap.isModifier(hidUsage: 0xE1))
    }

    func testMacShortcutsAreControlArrows() {
        func macCodes(_ s: SystemShortcut) -> [UInt16?] {
            s.events.map { (e: InputEvent) -> UInt16? in if case let .key(usage, _) = e { return KeyMap.macKeyCode(forHIDUsage: usage) } else { return nil } }
        }
        XCTAssertEqual(macCodes(.missionControl), [0x3B, 0x7E, 0x7E, 0x3B])     // Control, Up
        XCTAssertEqual(macCodes(.appWindows), [0x3B, 0x7D, 0x7D, 0x3B])         // Control, Down
        XCTAssertEqual(SystemShortcut.available(on: .mac), [.missionControl, .appWindows])
    }

    func testShortcutsFitEachSystemAndLeaveNothingHeld() {
        XCTAssertEqual(SystemShortcut.available(on: .windows), [.start, .switchWindows, .taskManager])
        XCTAssertEqual(SystemShortcut.available(on: .linux), [.activities, .runCommand])
        XCTAssertEqual(SystemShortcut.available(on: .other), [])
        func usages(_ s: SystemShortcut) -> [UInt16] {
            s.events.compactMap { (e: InputEvent) -> UInt16? in if case let .key(usage, _) = e { return usage } else { return nil } }
        }
        XCTAssertEqual(usages(.switchWindows), [0xE0, 0xE2, 0x2B, 0x2B, 0xE2, 0xE0])  // Control, Alt, Tab
        XCTAssertEqual(usages(.runCommand), [0xE2, 0x3B, 0x3B, 0xE2])                 // Alt, F2
        for s in SystemShortcut.allCases {
            var held = Set<UInt16>()
            for case let .key(usage, down) in s.events { if down { held.insert(usage) } else { held.remove(usage) } }
            XCTAssertTrue(held.isEmpty, s.rawValue)
        }
    }

    func testWindowsAndLinuxKindsAreKept() {
        XCTAssertEqual(DeviceInfo(kind: .pc, model: "Windows PC", os: nil).checked.platform, .windows)
        XCTAssertEqual(DeviceInfo(kind: .linux, model: nil, os: nil).checked.platform, .linux)
        XCTAssertEqual(DeviceInfo(kind: .macmini, model: nil, os: nil).checked.platform, .mac)
        var future = DeviceInfo(kind: .mac, model: nil, os: nil)
        future.kind = "toaster"
        XCTAssertEqual(future.checked.platform, .other)
    }

    func testArrowsAndFunctionKeysCarryFnFlag() {
        for usage: UInt16 in [0x4F, 0x50, 0x51, 0x52] {                         // arrows
            let code = try! XCTUnwrap(KeyMap.macKeyCode(forHIDUsage: usage))
            XCTAssertTrue(KeyMap.isArrow(macKeyCode: code))
            XCTAssertTrue(KeyMap.carriesFnFlag(macKeyCode: code))
        }
        for usage: UInt16 in [0x3A, 0x45, 0x4A, 0x4C, 0x4E] {                   // F1, F12, Home, Fwd Delete, Page Down
            let code = try! XCTUnwrap(KeyMap.macKeyCode(forHIDUsage: usage))
            XCTAssertFalse(KeyMap.isArrow(macKeyCode: code))
            XCTAssertTrue(KeyMap.carriesFnFlag(macKeyCode: code))
        }
        for usage: UInt16 in [0x04, 0x28, 0x2C, 0xE0] {                         // a, Return, Space, Control
            XCTAssertFalse(KeyMap.carriesFnFlag(macKeyCode: KeyMap.macKeyCode(forHIDUsage: usage)!))
        }
    }

    func testTerminalSupportIsOptionalOnTheWire() throws {
        let old = try JSONDecoder().decode(Refused.self, from: Data(#"{"reason":"no"}"#.utf8))
        XCTAssertNil(old.noTerminal)
        let new = try JSONDecoder().decode(Refused.self, from: JSONEncoder().encode(Refused(reason: "no", noTerminal: true)))
        XCTAssertEqual(new.noTerminal, true)
        let ok = AuthOK(hostID: "h", hostName: "n", via: .tailscale, peerDescription: nil, displays: [])
        XCTAssertNil(ok.hostsTerminal)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(ok), as: UTF8.self).contains("hostsTerminal"))
    }
}

final class OneTimePairingTests: XCTestCase {
    private let json = #"{"hostID":"H","hostName":"PC","deviceID":"D","deviceSecret":"AAAA","routes":{"tailcatAddress":"tc"},"port":7300"#

    func testOneTimeIsReadWhenSent() throws {
        let r = try JSONDecoder().decode(PairResponse.self, from: Data((json + #","oneTime":true}"#).utf8))
        XCTAssertEqual(r.oneTime, true)
    }

    func testHostsThatDontSendItAreLasting() throws {
        let r = try JSONDecoder().decode(PairResponse.self, from: Data((json + "}").utf8))
        XCTAssertNil(r.oneTime)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(r), as: UTF8.self).contains("oneTime"))
    }
}
