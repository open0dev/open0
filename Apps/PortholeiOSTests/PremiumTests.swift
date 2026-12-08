// SPDX-License-Identifier: Apache-2.0

import StoreKitTest
import XCTest
@testable import Porthole

@MainActor
final class PremiumTests: XCTestCase {
    private var store: SKTestSession!

    override func setUp() async throws {
        store = try SKTestSession(configurationFileNamed: "Porthole")
        store.resetToDefaultState()
        store.clearTransactions()
        store.disableDialogs = true
    }

    override func tearDown() async throws { store.clearTransactions() }

    func testBuildsFromSourceAreUnlocked() async {
        let p = Premium(required: false)
        let open = await p.check()
        XCTAssertTrue(open)
    }

    func testLockedUntilBought() async {
        let p = Premium(required: true)
        let open = await p.check()
        XCTAssertFalse(open)
    }

    /// Source builds show no badges; the App Store app shows them locked until bought (buying: the tests below).
    func testBadge() {
        XCTAssertNil(Premium(required: false).badge)
        XCTAssertEqual(Premium(required: true).badge, false)
        XCTAssertEqual(PremiumBadge.spoken(false), "Premium")
        XCTAssertEqual(PremiumBadge.spoken(true), "Premium, included")
    }

    func testPricesAndTrial() async throws {
        let p = Premium(required: true)
        await p.load()
        XCTAssertEqual(p.yearly?.displayPrice, "$3.99")
        XCTAssertEqual(p.lifetime?.displayPrice, "$9.99")
        XCTAssertEqual(p.trial, "7 days")
    }

    func testYearlyUnlocksAndExpiryLocks() async throws {
        let p = Premium(required: true)
        await p.load()
        await p.buy(try XCTUnwrap(p.yearly))
        XCTAssertEqual(p.plan, .yearly)
        await p.load()
        XCTAssertNil(p.trial, "one trial per account")
        try store.expireSubscription(productIdentifier: Premium.yearlyID)
        // StoreKit takes about 15 seconds to notice.
        for _ in 0..<300 where p.unlocked { try await Task.sleep(for: .milliseconds(100)); await p.refresh() }
        XCTAssertFalse(p.unlocked)
    }

    func testLifetimeUnlocksAndRefundLocks() async throws {
        let p = Premium(required: true)
        await p.load()
        await p.buy(try XCTUnwrap(p.lifetime))
        XCTAssertEqual(p.plan, .lifetime)
        let t = try XCTUnwrap(store.allTransactions().first)
        try store.refundTransaction(identifier: UInt(t.identifier))
        for _ in 0..<50 where p.unlocked { try await Task.sleep(for: .milliseconds(100)); await p.refresh() }
        XCTAssertFalse(p.unlocked)
    }

    func testLifetimeWinsOverYearly() async throws {
        let p = Premium(required: true)
        await p.load()
        await p.buy(try XCTUnwrap(p.lifetime))
        await p.buy(try XCTUnwrap(p.yearly))
        XCTAssertEqual(p.plan, .lifetime)
    }
}
