// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import XCTest
@testable import Porthole

/// Get Help on a PC pairs for one session: the host is forgotten when that session closes.
@MainActor
final class OneTimeHostTests: XCTestCase {
    private func host(oneTime: Bool?) -> PairedHost {
        PairedHost(id: "one-time-test-\(UUID().uuidString)", name: "PC", deviceID: "D", deviceSecret: Data(repeating: 1, count: 32),
                   routes: HostRoutes(tailcatAddress: "tc-address", tailscaleEndpoint: nil), port: 7300, pairedAt: Date(),
                   oneTime: oneTime)
    }

    func testAOneTimeHostGoesWhenItsSessionCloses() throws {
        let hosts = HostsModel()
        let pc = host(oneTime: true)
        defer { hosts.remove(pc) }
        try hosts.upsert(pc)
        XCTAssertTrue(hosts.hosts.contains { $0.id == pc.id })
        hosts.sessionClosed(pc)
        XCTAssertFalse(hosts.hosts.contains { $0.id == pc.id })
    }

    func testOtherHostsStay() throws {
        let hosts = HostsModel()
        let mac = host(oneTime: nil)
        defer { hosts.remove(mac) }
        try hosts.upsert(mac)
        hosts.sessionClosed(mac)
        XCTAssertTrue(hosts.hosts.contains { $0.id == mac.id })
    }
}
