// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import XCTest
@testable import Porthole

/// Without Premium: one computer's screen, the first one added. Nothing is ever deleted.
final class FreeTierTests: XCTestCase {
    private func host(_ id: String, added: TimeInterval, oneTime: Bool? = nil, synced: Bool = false) -> PairedHost {
        PairedHost(id: id, name: id, deviceID: nil, deviceSecret: nil,
                   routes: HostRoutes(tailcatAddress: nil, tailscaleEndpoint: synced ? nil : "\(id).example.ts.net:7300"),
                   port: 7300, pairedAt: Date(timeIntervalSince1970: added), fromSync: synced ? true : nil, oneTime: oneTime)
    }

    func testAddingIsFreeOnlyWithNoComputer() {
        XCTAssertTrue(FreeTier.canAdd([], premium: false))
        XCTAssertFalse(FreeTier.canAdd([host("a", added: 1)], premium: false), "the second needs Premium")
        XCTAssertTrue(FreeTier.canAdd([host("a", added: 1)], premium: true))
        XCTAssertTrue(FreeTier.canAdd([host("a", added: 1), host("b", added: 2)], premium: true))
    }

    func testTheDemoAndGetHelpDontCount() {
        let pc = host("pc", added: 1, oneTime: true)
        let demo = host(DemoMac.id, added: 0)
        XCTAssertTrue(FreeTier.canAdd([pc, demo], premium: false))
        XCTAssertNil(FreeTier.freeID([pc, demo]))
        XCTAssertEqual(FreeTier.freeID([pc, demo, host("a", added: 5)]), "a")
    }

    func testTheFreeOneIsTheFirstAddedWhateverTheOrder() {
        let list = [host("c", added: 30), host("a", added: 10), host("b", added: 20)]
        XCTAssertEqual(FreeTier.freeID(list), "a")
        XCTAssertEqual(FreeTier.freeID(list.reversed()), "a")
        XCTAssertEqual(FreeTier.freeID([host("y", added: 1), host("x", added: 1)]), "x", "a tie goes by ID")
        XCTAssertNil(FreeTier.freeID([]))
    }

    func testOnlyTheFreeOneOpensWithoutPremium() {
        let a = host("a", added: 1), b = host("b", added: 2), c = host("c", added: 3)
        let list = [c, b, a]
        XCTAssertTrue(FreeTier.canOpen(a, kind: .screen, among: list, premium: false))
        XCTAssertFalse(FreeTier.canOpen(b, kind: .screen, among: list, premium: false))
        XCTAssertFalse(FreeTier.canOpen(c, kind: .screen, among: list, premium: false))
        XCTAssertFalse(FreeTier.isLocked(a, among: list, premium: false))
        XCTAssertTrue(FreeTier.isLocked(b, among: list, premium: false))
        for h in list {
            XCTAssertTrue(FreeTier.canOpen(h, kind: .screen, among: list, premium: true))
            XCTAssertTrue(FreeTier.canOpen(h, kind: .terminal, among: list, premium: true))
            XCTAssertFalse(FreeTier.isLocked(h, among: list, premium: true))
        }
    }

    func testForgettingTheFreeOneFreesTheNext() {
        let a = host("a", added: 1), b = host("b", added: 2)
        XCTAssertTrue(FreeTier.isLocked(b, among: [a, b], premium: false))
        XCTAssertFalse(FreeTier.isLocked(b, among: [b], premium: false))
    }

    func testTheTerminalNeedsPremiumExceptOnTheDemo() {
        let a = host("a", added: 1)
        XCTAssertFalse(FreeTier.canOpen(a, kind: .terminal, among: [a], premium: false))
        let demo = host(DemoMac.id, added: 0)
        XCTAssertTrue(FreeTier.canOpen(demo, kind: .terminal, among: [a], premium: false))
        XCTAssertTrue(FreeTier.canOpen(demo, kind: .screen, among: [a], premium: false))
    }

    func testGetHelpOnAPCStaysFree() {
        let a = host("a", added: 1), pc = host("pc", added: 5, oneTime: true)
        XCTAssertFalse(FreeTier.isLocked(pc, among: [a, pc], premium: false))
        XCTAssertTrue(FreeTier.canOpen(pc, kind: .screen, among: [a, pc], premium: false))
    }

    /// iCloud sync brought several: the first is free, and pairing it here is free too.
    func testPairingTheFreeOneFromICloudIsFree() {
        let a = host("a", added: 1, synced: true), b = host("b", added: 2, synced: true)
        XCTAssertTrue(FreeTier.canAdd([a, b], pairing: a, premium: false))
        XCTAssertFalse(FreeTier.canAdd([a, b], pairing: b, premium: false))
        XCTAssertTrue(FreeTier.canAdd([a, b], pairing: b, premium: true))
    }

    /// Calls are free; answering them without a tap is Premium, and never for the demo or Get Help.
    func testAutoAnswerIsPremiumAndNeverForTheDemoOrGetHelp() {
        let a = host("a", added: 1)
        XCTAssertFalse(FreeTier.canAutoAnswer(a, premium: false))
        XCTAssertTrue(FreeTier.canAutoAnswer(a, premium: true))
        XCTAssertFalse(FreeTier.canAutoAnswer(host("pc", added: 2, oneTime: true), premium: true))
        XCTAssertFalse(FreeTier.canAutoAnswer(host(DemoMac.id, added: 0), premium: true))
    }

    func testTheAutoAnswerSwitchIsPerComputerAndOffByDefault() {
        let defaults = UserDefaults(suiteName: "AutoAnswerTests")!
        defaults.removePersistentDomain(forName: "AutoAnswerTests")
        XCTAssertFalse(AutoAnswerStore.isOn("a", defaults: defaults))
        AutoAnswerStore.set(true, hostID: "a", defaults: defaults)
        XCTAssertTrue(AutoAnswerStore.isOn("a", defaults: defaults))
        XCTAssertFalse(AutoAnswerStore.isOn("b", defaults: defaults))
        AutoAnswerStore.forget("a", defaults: defaults)
        XCTAssertFalse(AutoAnswerStore.isOn("a", defaults: defaults))
    }
}
