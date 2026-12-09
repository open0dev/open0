// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import XCTest
@testable import Porthole

@MainActor
final class RouteChoiceTests: XCTestCase {
    private func mac(tailscale: Bool = true, direct: Bool = true) -> PairedHost {
        PairedHost(id: "mac", name: "Mac", deviceID: direct ? "device" : nil, deviceSecret: direct ? Data([1]) : nil,
                   routes: HostRoutes(tailcatAddress: direct ? "tailcat-address" : nil, tailscaleEndpoint: tailscale ? "mac.example.ts.net:7300" : nil),
                   port: 7300, pairedAt: Date())
    }

    private func answer(via: ConnectionMode, needsApproval: Bool = false) -> HostsModel.Probe {
        var ok = AuthOK(hostID: "mac", hostName: "Mac", via: via, peerDescription: nil, displays: [])
        ok.needsApproval = needsApproval ? true : nil
        return HostsModel.Probe(result: .success(ok), via: via)
    }

    func testTheCardNamesTheWayItLastWent() {
        var h = mac()
        XCTAssertEqual(h.shownRoute, .tailscale, "tried first")
        h.lastRoute = .tailcat
        XCTAssertEqual(h.shownRoute, .tailcat)
        h.preferredRoute = .tailscale
        XCTAssertEqual(h.shownRoute, .tailscale, "a choice wins")
        XCTAssertEqual(mac(tailscale: false).shownRoute, .tailcat)
        var gone = mac(direct: false)
        gone.lastRoute = .tailcat
        XCTAssertEqual(gone.shownRoute, .tailscale, "a way it no longer has")
    }

    func testDirectThatWorksBeatsTailscaleWaitingForApproval() {
        let best = HostsModel.better(answer(via: .tailcat), answer(via: .tailscale, needsApproval: true), last: nil)
        XCTAssertEqual(best.via, .tailcat)
        let off = HostsModel.Probe(result: .failure(ConnectorError.noRoute("off")), via: nil)
        XCTAssertEqual(HostsModel.better(off, answer(via: .tailscale, needsApproval: true), last: .tailcat).via, .tailscale)
    }

    func testBothWorkingKeepsTheWayLastUsed() {
        XCTAssertEqual(HostsModel.better(answer(via: .tailcat), answer(via: .tailscale), last: .tailcat).via, .tailcat)
        XCTAssertEqual(HostsModel.better(answer(via: .tailcat), answer(via: .tailscale), last: nil).via, .tailscale)
    }

    func testTailcatIsCalledDirect() {
        XCTAssertEqual(ConnectionMode.label(stored: "Tailcat"), ConnectionMode.tailcat.label)
        XCTAssertEqual(ConnectionMode.label(stored: "Tailscale"), "Tailscale")
    }
}
