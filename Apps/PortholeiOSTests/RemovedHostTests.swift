// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import XCTest
@testable import Porthole

/// A computer that removed this device says so for a few minutes, to whichever connection asks first
/// (a check, the approvals listener, a session). Any of them hearing it must make the list forget that computer.
@MainActor
final class RemovedHostTests: XCTestCase {
    private func host() -> PairedHost {
        PairedHost(id: "removed-test-\(UUID().uuidString)", name: "PC", deviceID: "D", deviceSecret: Data(repeating: 1, count: 32),
                   routes: HostRoutes(tailcatAddress: "tc-address", tailscaleEndpoint: nil), port: 7300, pairedAt: Date())
    }

    func testAnyConnectionHearingRemovedForgetsTheComputer() throws {
        let hosts = HostsModel()
        let pc = host(), other = host()
        defer { hosts.remove(pc); hosts.remove(other) }
        try hosts.upsert(pc)
        try hosts.upsert(other)
        NotificationCenter.default.post(name: Connector.removedNotification, object: pc.id)
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !hosts.hosts.contains { $0.id == pc.id } }
        }, object: nil)
        wait(for: [gone], timeout: 2)
        XCTAssertTrue(hosts.hosts.contains { $0.id == other.id })
    }

    func testRemovedIsStillReadFromARefusal() throws {
        let refused = try JSONDecoder().decode(Refused.self, from: Data(#"{"reason":"PC removed this device.","code":"removed"}"#.utf8))
        XCTAssertEqual(refused.code, .removed)
    }
}
