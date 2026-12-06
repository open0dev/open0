// SPDX-License-Identifier: Apache-2.0
// Why the apps share one Tailcat client per Mac (Apps/PortholeShared/TailcatClients.swift): a second client with the
// same key makes the Mac reset the device's path, and the first client's open connection stalls for good. A second
// connection on the same client is fine. Needs the internet (a relay), so it runs only with OPEN0_SAMEKEY=1:
//   OPEN0_SAMEKEY=1 swift test --filter TailcatSameKeyProbe
// Measured Dec 2026: second client 9 answered then 9 stalls; second connection 49 answered, 0 stalls.

import XCTest
import PortholeCore

final class TailcatSameKeyProbe: XCTestCase {
    private func run(secondClient: Bool) async throws -> (answered: Int, stalls: Int) {
        let serverID = try Identity.generate(), me = try Identity.generate()
        let server = try TailcatServer(configuration: .init(identity: serverID, relay: .automatic, allowedClients: [me.publicKey]))
        let listener = try await server.listen(on: 7399)
        let address = try await server.start()
        let echo = Task {
            for try await c in listener.connections {
                Task { while let d = try? await c.receive(), !d.isEmpty { try? await c.send(d) } }
            }
        }
        defer { echo.cancel() }

        let a = try TailcatClient(address: address, identity: me)
        let conn = try await a.connect(port: 7399, timeout: .seconds(20))
        var answered = 0, stalls = 0
        let start = ContinuousClock.now
        var extra: Task<Void, Never>?
        while ContinuousClock.now - start < .seconds(25) {
            if extra == nil, ContinuousClock.now - start > .seconds(4) {
                extra = Task {
                    // A status check: its own client (TestFlight) or a second connection on the same one (the fix).
                    let c = secondClient ? (try? TailcatClient(address: address, identity: me)) : a
                    guard let c else { return }
                    if let x = try? await c.connect(port: 7399, timeout: .seconds(15)) {
                        try? await x.send(Data("probe".utf8)); _ = try? await x.receive(timeout: .seconds(5)); await x.close()
                    }
                    if secondClient { try? await Task.sleep(for: .seconds(8)); await c.close() }
                }
            }
            try await conn.send(Data("ping".utf8))
            if let d = try? await conn.receive(timeout: .seconds(2)), !d.isEmpty { answered += 1 } else { stalls += 1 }
            try await Task.sleep(for: .milliseconds(500))
        }
        print("SAMEKEY secondClient=\(secondClient) answered=\(answered) stalls=\(stalls)")
        await conn.close(); await a.close(); await server.close()
        return (answered, stalls)
    }

    func testSecondClientStallsTheFirst() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPEN0_SAMEKEY"] == "1")
        let r = try await run(secondClient: true)
        XCTAssertGreaterThan(r.stalls, 0, "Tailcat no longer resets the path: the shared client may not be needed")
    }

    func testSecondConnectionOnSameClient() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPEN0_SAMEKEY"] == "1")
        let r = try await run(secondClient: false)
        XCTAssertEqual(r.stalls, 0, "a second connection on the same client stalled the first")
    }
}
