// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import XCTest
@testable import Porthole

/// The iPhone's side of the Apple Watch app: what crosses, and that it never claims more than happened.
@MainActor
final class WatchBridgeTests: XCTestCase {
    private let routes = HostRoutes(tailcatAddress: "tailcat-address-value", tailscaleEndpoint: "mac.example.ts.net:7300")

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: WatchBridge.answersKey)
    }

    func testMessagesRoundTrip() throws {
        let commands: [WatchCommand] = [.refresh, .answer(request: "r", allow: true), .disconnect(mac: "m", session: "s"),
                                        .stopAI(mac: "m"), .endAll(pauseMinutes: 60), .endAll(pauseMinutes: nil)]
        for c in commands { XCTAssertEqual(WatchWire.decode(WatchCommand.self, WatchWire.encode(c)), c) }

        let state = WatchState(macs: [WatchMac(mac: ListedMac(id: "m", name: "Studio", terminal: true, last: Date(timeIntervalSince1970: 1000), symbol: "macstudio"),
                                               online: true, sessions: [WatchSession(id: "s", peer: "iPad", kind: .screen, since: Date(timeIntervalSince1970: 2000))])],
                               requests: [WatchRequest(id: "r", kind: .pairing, macID: "m", macName: "Studio", from: "iPad", text: "Pair",
                                                       code: "1234", expires: Date(timeIntervalSince1970: 3000))],
                               asOf: Date(timeIntervalSince1970: 4000))
        XCTAssertEqual(WatchWire.decode(WatchState.self, WatchWire.encode(state)), state)
    }

    /// Only names, kinds, times and requests: nothing that looks like an address or a secret.
    func testStateCarriesNoSecrets() throws {
        let bridge = WatchBridge()
        let host = PairedHost(id: "h1", name: "Studio", deviceID: "dev", deviceSecret: Data(repeating: 7, count: 32),
                              routes: routes, port: 7300, pairedAt: Date())
        bridge.update([host])
        let json = try XCTUnwrap(WatchWire.encode(bridge.state).flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(json.contains("Studio"))
        for word in ["dev", "secret", "tailcat-address", "example.ts.net", "7300", "route", "key", "BwcH"] { XCTAssertFalse(json.contains(word), word) }
    }

    func testEndAllSaysWhatHappened() async {
        let bridge = WatchBridge()
        var stopped = 0
        bridge.update([PairedHost(id: "h1", name: "Studio", routes: routes, port: 7300, pairedAt: Date())])
        bridge.began("a", mac: "h1", kind: .screen) { stopped += 1 }
        XCTAssertEqual(bridge.state.macs.first?.sessions.count, 1)

        let r = await bridge.handle(.endAll(pauseMinutes: 60))
        XCTAssertTrue(r.ok)
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(r.state?.sessionCount, 0)
        XCTAssertTrue(r.message?.contains("pause") == true, "the pause isn't done yet and must say so")

        let again = await bridge.handle(.endAll(pauseMinutes: nil))
        XCTAssertFalse(again.ok)
    }

    func testAnswersAreRefusedWhenOffOrUnknown() async {
        let bridge = WatchBridge()
        let unknown = await bridge.handle(.answer(request: "nope", allow: true))
        XCTAssertFalse(unknown.ok)

        bridge.ask(WatchRequest(id: "r", kind: .confirm, macID: "h1", macName: "Studio", from: "Claude", text: "Send", expires: Date().addingTimeInterval(60)))
        let noHandler = await bridge.handle(.answer(request: "r", allow: true))
        XCTAssertFalse(noHandler.ok, "no Mac can take answers until the approve session exists")

        var answered: [Bool] = []
        bridge.answerHandler = { _, allow in answered.append(allow); return true }
        UserDefaults.standard.set(false, forKey: WatchBridge.answersKey)
        let off = await bridge.handle(.answer(request: "r", allow: true))
        XCTAssertFalse(off.ok)
        XCTAssertEqual(answered, [])

        UserDefaults.standard.set(true, forKey: WatchBridge.answersKey)
        let deny = await bridge.handle(.answer(request: "r", allow: false))
        XCTAssertTrue(deny.ok)
        XCTAssertEqual(answered, [false])
        let twice = await bridge.handle(.answer(request: "r", allow: true))
        XCTAssertFalse(twice.ok, "a request takes one answer")
    }

    func testStatusLightsShowOnTheWatch() {
        let bridge = WatchBridge()
        bridge.update([PairedHost(id: "a", name: "A", routes: routes, port: 7300, pairedAt: Date()),
                       PairedHost(id: "b", name: "B", routes: routes, port: 7300, pairedAt: Date()),
                       PairedHost(id: "c", name: "C", routes: routes, port: 7300, pairedAt: Date())])
        bridge.statuses(["a": .ready, "b": .off("asleep"), "c": .checking])
        XCTAssertEqual(bridge.state.macs.map(\.online), [true, false, nil])
        bridge.statuses(["a": .noAccess("no"), "b": .checking, "c": .off("x")])
        XCTAssertEqual(bridge.state.macs.map(\.online), [true, false, false], "checking keeps the last known light")
    }

    func testExpiredRequestsAreNotSent() {
        let bridge = WatchBridge()
        bridge.ask(WatchRequest(id: "old", kind: .consent, macID: "h1", macName: "Studio", from: "Claude", text: "See", expires: Date().addingTimeInterval(-1)))
        XCTAssertTrue(bridge.state.requests.isEmpty)
    }
}
