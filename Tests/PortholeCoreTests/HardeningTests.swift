// SPDX-License-Identifier: Apache-2.0
// Things a hostile peer could try.

import Network
import XCTest
import TailcatKit
@testable import PortholeCore

final class HardeningTests: XCTestCase {
    func testManyUnknownFramesDoNotOverflowTheStack() throws {
        var decoder = FrameDecoder()
        decoder.append(Data(repeating: 0, count: 0))
        var flood = Data()
        for _ in 0..<52_000 { flood.append(contentsOf: [0, 0, 0, 1, 250]) }
        decoder.append(flood + Wire.encode(.ping))
        XCTAssertEqual(try decoder.next()?.type, .ping)
    }

    func testUnknownPeersGetASmallFrameLimit() {
        var decoder = FrameDecoder()
        decoder.limit = Wire.maxUnknownPeerFrame
        decoder.append(Data([0, 2, 0, 0]))
        XCTAssertThrowsError(try decoder.next())
    }

    func testTimeoutEndsASilentTCPConnection() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        var held: [NWConnection] = []
        listener.newConnectionHandler = { held.append($0); $0.start(queue: .main) }
        listener.start(queue: .main)
        await fulfillment(of: [ready], timeout: 5)
        let stream = try await NWStream.connect(host: "127.0.0.1", port: listener.port!.rawValue)
        let began = Date()
        do {
            _ = try await withTimeout(.milliseconds(300)) { try await stream.receive() }
            XCTFail("expected a timeout")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        listener.cancel()
    }

    func testOwnAddressesAreLocal() {
        XCTAssertTrue(TailscaleInterface.isLocal("127.0.0.1"))
        XCTAssertTrue(TailscaleInterface.isLocal("::1"))
        XCTAssertFalse(TailscaleInterface.isLocal("192.0.2.1"))
        if let mine = TailscaleInterface.tailnetIPv4() { XCTAssertTrue(TailscaleInterface.isLocal(mine)) }
    }

    func testOnlyTailnetAddressesCount() {
        func ip(_ s: String) -> String? { TailscaleInterface.tailnetIP(.hostPort(host: NWEndpoint.Host(s), port: 1)) }
        XCTAssertNotNil(ip("100.64.0.1"))
        XCTAssertNotNil(ip("fd7a:115c:a1e0::1"))
        for s in ["192.0.2.1", "100.128.0.1", "fd7a:115c:a1e1::1", "::1", "example.com"] { XCTAssertNil(ip(s), s) }
    }

    func testPairingCodeDependsOnTokenAndDevice() {
        let t = Data(repeating: 1, count: 24)
        let code = PairingCode.digits(token: t, deviceKey: "a")
        XCTAssertEqual(code.count, 4)
        XCTAssertEqual(code, PairingCode.digits(token: t, deviceKey: "a"))
        XCTAssertNotEqual((0..<8).map { PairingCode.digits(token: t, deviceKey: "\($0)") }, Array(repeating: code, count: 8))
    }

    /// Real network: the stand-in key keeps strangers out when no device is paired.
    func testAllowlistWithOnlyTheStandInKeyRefusesOthers() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PORTHOLE_NETWORK_TESTS"] == "1")
        for (allowed, expected) in [([], true), ([try Identity.generate().publicKey], false)] {
            let server = try TailcatServer(configuration: .init(allowedClients: allowed))
            let listener = try await server.listen(on: 7300)
            let accept = Task { for try await _ in listener.connections {} }
            let address = try await server.start()
            let client = try TailcatClient(address: address, identity: try Identity.generate())
            let reached = (try? await client.connect(port: 7300, timeout: .seconds(12))) != nil
            XCTAssertEqual(reached, expected)
            accept.cancel()
            await client.close()
            await server.close()
        }
    }

    func testVersionsAndReleases() throws {
        XCTAssertLessThan(AppVersion("0.2.9")!, AppVersion("v0.10")!)
        XCTAssertEqual(AppVersion("1.0")!, AppVersion("1")!)
        for bad in ["", "v", "1..2", "1.2-beta", "../1", "1.2.3.4.5"] { XCTAssertNil(AppVersion(bad), bad) }
        func release(_ tag: String, draft: Bool = false, host: String = "github.com/open0dev/open0") -> String {
            let v = tag.dropFirst()
            return "{\"tag_name\":\"\(tag)\",\"draft\":\(draft),\"assets\":[{\"name\":\"x\",\"browser_download_url\":\"https://\(host)/releases/download/\(tag)/Open0-\(v)-mac.zip\"}]}"
        }
        let json = "[" + [release("v0.2.1"), release("v0.3.0"), release("v9.0", draft: true), release("v8.0", host: "example.com/x/y")].joined(separator: ",") + "]"
        let found = GitHubRelease.newest(in: try JSONDecoder().decode([GitHubRelease].self, from: Data(json.utf8)))
        XCTAssertEqual(found?.version.description, "0.3.0")

        // Releases from before the move to the organization still count. Other owners are refused.
        let moved = "[" + [release("v0.4.1", host: "github.com/h4ux/open0"), release("v0.4.2"), release("v0.5.0", host: "github.com/someone/open0")].joined(separator: ",") + "]"
        let newest = GitHubRelease.newest(in: try JSONDecoder().decode([GitHubRelease].self, from: Data(moved.utf8)))
        XCTAssertEqual(newest?.version.description, "0.4.2")
        XCTAssertEqual(newest?.download.absoluteString, "https://github.com/open0dev/open0/releases/download/v0.4.2/Open0-0.4.2-mac.zip")

        // Release candidates: before their final release, and offered only when asked for.
        XCTAssertEqual(AppVersion("v0.5.0-rc1")?.description, "0.5.0-rc1")
        XCTAssertLessThan(AppVersion("0.4.2")!, AppVersion("0.5.0-rc1")!)
        XCTAssertLessThan(AppVersion("0.5.0-rc1")!, AppVersion("0.5.0-rc2")!)
        XCTAssertLessThan(AppVersion("0.5.0-rc2")!, AppVersion("0.5.0")!)
        XCTAssertLessThan(AppVersion("0.5.0")!, AppVersion("0.5.1-rc1")!)
        for bad in ["0.5.0-rc", "0.5.0-rc0", "0.5.0-beta1", "0.5.0-rc1-x", "0.5.0-", "-rc1", "0.5.0-rc.1"] { XCTAssertNil(AppVersion(bad), bad) }
        let rc = "[" + [release("v0.4.2"), release("v0.5.0-rc1"), release("windows-v0.1.0-rc1")].joined(separator: ",") + "]"
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: Data(rc.utf8))
        XCTAssertEqual(GitHubRelease.newest(in: releases)?.version.description, "0.4.2")
        let beta = GitHubRelease.newest(in: releases, candidates: true)
        XCTAssertEqual(beta?.version.description, "0.5.0-rc1")
        XCTAssertEqual(beta?.download.absoluteString, "https://github.com/open0dev/open0/releases/download/v0.5.0-rc1/Open0-0.5.0-rc1-mac.zip")
    }
}

final class PostQuantumTests: XCTestCase {
    /// Every Tailcat identity the Mac makes carries a real pre-shared key: it's what keeps recorded sessions safe
    /// from a future quantum computer (SECURITY.md, "Post-quantum").
    func testNewIdentitiesHavePresharedKeys() throws {
        for _ in 0..<5 { XCTAssertTrue(PostQuantum.hasPresharedKey(try Identity.generate())) }
    }

    func testSavedIdentityKeepsItsPresharedKey() throws {
        let identity = try Identity.generate()
        let reloaded = try Identity(json: identity.json)
        XCTAssertTrue(PostQuantum.hasPresharedKey(reloaded))
    }

    func testAllZeroKeyIsCaught() throws {
        let identity = try Identity.generate()
        var keys = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(identity.json.utf8)) as? [String: String])
        keys["preshared_key"] = "psk:" + String(repeating: "0", count: 64)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: keys), as: UTF8.self)
        guard let zero = try? Identity(json: json) else { return }     // TailcatKit may refuse it outright, which is fine
        XCTAssertFalse(PostQuantum.hasPresharedKey(zero))
    }
}
