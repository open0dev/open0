// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import Porthole

/// Home screen groups: names, moving computers, and what survives a restart.
@MainActor
final class MacGroupsTests: XCTestCase {
    func testCreateCleansTheName() {
        var g = MacGroups()
        XCTAssertNil(g.create("   "))
        XCTAssertEqual(g.create("  Office \n")?.name, "Office")
        XCTAssertEqual(g.create(String(repeating: "x", count: 100))?.name.count, MacGroups.maxName)
        XCTAssertEqual(g.groups.map(\.name).count, 2)
    }

    func testRenameKeepsOldNameWhenEmpty() {
        var g = MacGroups()
        let office = g.create("Office")!
        g.rename(office.id, to: "Studio")
        XCTAssertEqual(g.groups.first?.name, "Studio")
        g.rename(office.id, to: " ")
        XCTAssertEqual(g.groups.first?.name, "Studio")
    }

    func testMoveInAndOut() {
        var g = MacGroups()
        let home = g.create("Home")!, work = g.create("Work")!
        g.move("a", to: home.id)
        XCTAssertEqual(g.group(of: "a")?.id, home.id)
        g.move("a", to: work.id)            // one group at a time
        XCTAssertEqual(g.group(of: "a")?.id, work.id)
        g.move("a", to: nil)
        XCTAssertNil(g.group(of: "a"))
        g.move("a", to: UUID())             // a group that doesn't exist
        XCTAssertNil(g.group(of: "a"))
    }

    func testDeleteKeepsTheComputers() {
        var g = MacGroups()
        let home = g.create("Home")!
        g.move("a", to: home.id)
        g.delete(home.id)
        XCTAssertTrue(g.groups.isEmpty)
        XCTAssertNil(g.group(of: "a"))
        XCTAssertEqual(g.sections(["a", "b"], id: { $0 }).loose, ["a", "b"])
    }

    func testSectionsKeepListOrderAndEmptyGroups() {
        var g = MacGroups()
        let home = g.create("Home")!, work = g.create("Work")!, empty = g.create("Lab")!
        g.move("c", to: home.id)
        g.move("a", to: home.id)
        g.move("b", to: work.id)
        let s = g.sections(["a", "b", "c", "d"], id: { $0 })
        XCTAssertEqual(s.loose, ["d"])
        XCTAssertEqual(s.grouped.map(\.group.id), [home.id, work.id, empty.id])
        XCTAssertEqual(s.grouped.map(\.items), [["a", "c"], ["b"], []])
    }

    func testToggleCollapses() {
        var g = MacGroups()
        let home = g.create("Home")!
        XCTAssertFalse(g.groups[0].collapsed)
        g.toggle(home.id)
        XCTAssertTrue(g.groups[0].collapsed)
    }

    func testForget() {
        var g = MacGroups()
        let home = g.create("Home")!
        g.move("a", to: home.id)
        g.forget("a")
        XCTAssertNil(g.group(of: "a"))
    }

    func testStoreSavesAndReloads() throws {
        let suite = "MacGroupsTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGroupsStore(defaults: defaults)
        let home = try XCTUnwrap(store.value.create("Home"))
        store.value.move("a", to: home.id)
        store.value.toggle(home.id)
        let again = MacGroupsStore(defaults: defaults)
        XCTAssertEqual(again.value, store.value)
        XCTAssertEqual(again.value.group(of: "a")?.name, "Home")
        XCTAssertTrue(again.value.groups[0].collapsed)
        again.value.delete(home.id)
        XCTAssertNil(defaults.data(forKey: MacGroupsStore.key))
    }

    /// Only names and host ids: nothing that could open a computer.
    func testSavedDataHoldsNoSecrets() throws {
        var g = MacGroups()
        let home = g.create("Home")!
        g.move("host-1", to: home.id)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(g), encoding: .utf8))
        for word in ["secret", "tailcat", "address", "key"] { XCTAssertFalse(json.lowercased().contains(word), word) }
    }
}
