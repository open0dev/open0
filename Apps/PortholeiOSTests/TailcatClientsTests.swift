// SPDX-License-Identifier: Apache-2.0

import XCTest
import PortholeCore
@testable import Porthole

/// A second Tailcat client with this device's key would stall an open session, so connections to one Mac share
/// one client.
final class TailcatClientsTests: XCTestCase {
    private final class FakeClient: @unchecked Sendable {
        var closed = false
    }

    private func pool() -> ClientPool<FakeClient> {
        ClientPool(make: { _, _ in FakeClient() }, close: { $0.closed = true })
    }

    private func address(_ text: String) throws -> TailcatAddress {
        try XCTUnwrap(TailcatAddress(rawValue: "tc" + text))
    }

    func testOneClientPerMac() async throws {
        let pool = pool()
        let me = try Identity.generate()
        let mac = try address("mac"), other = try address("other")
        let a = try await pool.acquire(mac, identity: me)
        let b = try await pool.acquire(mac, identity: me)
        XCTAssertTrue(a === b, "a session and a status check share the client")
        let c = try await pool.acquire(other, identity: me)
        XCTAssertFalse(a === c, "another Mac gets its own")
        await pool.release(a)
        XCTAssertFalse(a.closed, "still in use")
        let d = try await pool.acquire(mac, identity: me)
        XCTAssertTrue(a === d, "still in use, so still shared")
        await pool.release(b)
        await pool.release(d)
        XCTAssertTrue(a.closed, "closed once nothing used it")
        let e = try await pool.acquire(mac, identity: me)
        XCTAssertFalse(a === e, "a fresh one after that")
        await pool.release(e)
        await pool.release(c)
        XCTAssertTrue(c.closed)
    }

    func testReleasingTwiceDoesNotCloseAnotherUsersClient() async throws {
        let pool = pool()
        let me = try Identity.generate()
        let mac = try address("mac")
        let a = try await pool.acquire(mac, identity: me)
        await pool.release(a)
        await pool.release(a)       // e.g. a stop after the connection already ended
        let b = try await pool.acquire(mac, identity: me)
        XCTAssertFalse(b.closed)
        await pool.release(b)
    }
}
