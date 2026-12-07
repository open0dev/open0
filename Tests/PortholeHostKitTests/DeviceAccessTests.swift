// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import PortholeCore
@testable import PortholeHostKit

final class DeviceAccessTests: XCTestCase {
    private let phone = InstallID.from(publicKey: "phone-key")
    private let laptop = InstallID.from(publicKey: "laptop-key")

    private func state(allowed: [TailnetDevice] = [], removed: [RemovedDevice] = [], trustOwn: Bool = false) -> HostState {
        var s = HostState()
        s.tailnetDevices = allowed
        s.removedDevices = removed
        s.settings.trustMyTailnetDevices = trustOwn
        return s
    }

    private func allowed(_ id: String, login: String? = "you@example.com") -> TailnetDevice {
        TailnetDevice(id: id, name: "Phone", login: login, allowedAt: Date())
    }

    func testInstallIDIsStableShortAndValid() {
        XCTAssertEqual(phone, InstallID.from(publicKey: "phone-key"))
        XCTAssertNotEqual(phone, laptop)
        XCTAssertEqual(phone.count, 32)
        XCTAssertTrue(InstallID.isValid(phone))
        XCTAssertFalse(InstallID.isValid(phone.uppercased()))
        XCTAssertFalse(InstallID.isValid("name:Phone"))
        XCTAssertFalse(InstallID.isValid(nil))
        XCTAssertFalse(phone.contains("phone-key"))
    }

    func testANewDeviceIsAskedAboutAndAProbeIsOnlyFlagged() {
        let s = state()
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: false), .ask)
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: true), .needsApproval)
    }

    func testAnAllowedDeviceComesInOnlyWithTheSameLogin() {
        let s = state(allowed: [allowed(phone)])
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: false), .allowed)
        // Same install ID from someone else's tailnet login: a stranger.
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "them@example.com", isOwner: false, probe: false), .ask)
        XCTAssertEqual(s.tailnetAccess(installID: laptop, key: laptop, login: "you@example.com", isOwner: true, probe: false), .ask)
    }

    func testOwnDevicesComeInWithoutAskingOnlyWhenTurnedOn() {
        XCTAssertEqual(state(trustOwn: true).tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: false), .allowOwner)
        XCTAssertEqual(state(trustOwn: true).tailnetAccess(installID: phone, key: phone, login: "them@example.com", isOwner: false, probe: false), .ask)
        XCTAssertEqual(state(trustOwn: false).tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: false), .ask)
    }

    func testARemovedDeviceIsToldEvenWhenProbing() {
        let s = state(removed: [RemovedDevice(installID: phone, login: "you@example.com", removedAt: Date())])
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: true), .removed)
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "you@example.com", isOwner: true, probe: false), .removed)
        // Another login with the same ID isn't told anything about it.
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: "them@example.com", isOwner: false, probe: true), .needsApproval)
    }

    func testARemovalIsForgottenAfterThirtyDays() {
        let old = RemovedDevice(installID: phone, login: nil, removedAt: Date().addingTimeInterval(-31 * 86_400))
        XCTAssertFalse(old.current)
        XCTAssertEqual(state(removed: [old]).tailnetAccess(installID: phone, key: phone, login: nil, isOwner: false, probe: true), .needsApproval)
    }

    func testARemovedDeviceIsToldForTenMinutesAfterItFirstHears() {
        var s = state(removed: [RemovedDevice(installID: phone, login: nil, removedAt: Date()),
                                RemovedDevice(deviceID: "D", tailcatPublicKey: "nodekey:abc", removedAt: Date())])
        let first = Date()
        s.markTold({ $0.installID == phone }, now: first)
        // Asked again (another connection from the same device): still told, and the clock doesn't restart.
        s.markTold({ $0.installID == phone }, now: first.addingTimeInterval(300))
        XCTAssertEqual(s.removedDevices[0].toldAt, first)
        XCTAssertNil(s.removedDevices[1].toldAt)
        XCTAssertEqual(s.tailnetAccess(installID: phone, key: phone, login: nil, isOwner: false, probe: true), .removed)
        XCTAssertTrue(s.removedDevices[0].isCurrent(at: first.addingTimeInterval(RemovedDevice.toldGrace - 1)))
        XCTAssertFalse(s.removedDevices[0].isCurrent(at: first.addingTimeInterval(RemovedDevice.toldGrace + 1)))
        // Never told: kept the full thirty days.
        XCTAssertTrue(s.removedDevices[1].isCurrent(at: first.addingTimeInterval(29 * 86_400)))
    }

    func testOldStateFilesStillLoad() throws {
        let json = #"{"hostID":"H","settings":{"mode":"auto","port":7300},"devices":[]}"#
        let s = try JSONDecoder().decode(HostState.self, from: Data(json.utf8))
        XCTAssertTrue(s.tailnetDevices.isEmpty)
        XCTAssertTrue(s.removedDevices.isEmpty)
        XCTAssertTrue(s.history.isEmpty)
        XCTAssertFalse(s.settings.trustMyTailnetDevices)
    }

    func testNewStateRoundTrips() throws {
        var s = HostState()
        s.tailnetDevices = [allowed(phone)]
        s.removedDevices = [RemovedDevice(deviceID: "D", tailcatPublicKey: "nodekey:abc", removedAt: Date()),
                            RemovedDevice(installID: phone, login: nil, removedAt: Date(), toldAt: Date())]
        s.history = [ConnectionRecord(deviceName: "Phone", deviceKey: phone, startedAt: Date(), seconds: 90, via: .tailscale, kind: .screen,
                                      averageMbps: 4.2, averageFPS: 55)]
        let back = try JSONDecoder().decode(HostState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.tailnetDevices, s.tailnetDevices)
        XCTAssertEqual(back.removedDevices, s.removedDevices)
        XCTAssertEqual(back.history, s.history)
    }

    func testMessagesStayCompatible() throws {
        // A hello from 0.6.0 has neither field; a 0.6.0 client ignores the new ones.
        let old = try JSONDecoder().decode(Hello.self, from: Data(#"{"protocolVersion":1,"deviceName":"Phone"}"#.utf8))
        XCTAssertNil(old.installID)
        XCTAssertNil(old.canWait)
        let refused = try JSONDecoder().decode(Refused.self, from: JSONEncoder().encode(Refused(reason: "No", code: .removed)))
        XCTAssertEqual(refused.code, .removed)
        let unknown = try JSONDecoder().decode(Refused.self, from: Data(#"{"reason":"No"}"#.utf8))
        XCTAssertNil(unknown.code)
        XCTAssertEqual(MessageType.waiting.rawValue, 8)
    }
}
