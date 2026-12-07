// SPDX-License-Identifier: Apache-2.0
// Groups on the home screen: names and which computer is in which, nothing else.
// Kept on this device only (UserDefaults), never synced: a group says nothing secret, but
// sync carries only what the Mac list needs.

import Foundation
import SwiftUI

struct MacGroup: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    /// Folded away on the home screen.
    var collapsed = false
}

/// Pure model, so it can be tested without a view.
struct MacGroups: Codable, Equatable {
    static let maxName = 40

    /// In the order they appear.
    private(set) var groups: [MacGroup] = []
    /// Computer (host id) → its group. A computer is in at most one group.
    private(set) var member: [String: UUID] = [:]

    /// Trimmed and shortened; nil when nothing is left.
    static func clean(_ name: String) -> String? {
        let s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : String(s.prefix(maxName))
    }

    /// A new group at the end. Nil for an empty name.
    @discardableResult
    mutating func create(_ name: String) -> MacGroup? {
        guard let name = Self.clean(name) else { return nil }
        let g = MacGroup(id: UUID(), name: name)
        groups.append(g)
        return g
    }

    /// An empty name keeps the old one.
    mutating func rename(_ id: UUID, to name: String) {
        guard let name = Self.clean(name), let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = name
    }

    /// Its computers stay, outside any group.
    mutating func delete(_ id: UUID) {
        groups.removeAll { $0.id == id }
        member = member.filter { $0.value != id }
    }

    /// Nil takes it out of its group. An unknown group does nothing.
    mutating func move(_ hostID: String, to group: UUID?) {
        guard let group else { member[hostID] = nil; return }
        guard groups.contains(where: { $0.id == group }) else { return }
        member[hostID] = group
    }

    mutating func toggle(_ id: UUID) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].collapsed.toggle()
    }

    /// Forget computers that are gone.
    mutating func forget(_ hostID: String) { member[hostID] = nil }

    func group(of hostID: String) -> MacGroup? {
        member[hostID].flatMap { id in groups.first { $0.id == id } }
    }

    /// Computers outside any group first, then each group with its computers, in the list's order.
    /// Empty groups are kept so they can be filled.
    func sections<T>(_ items: [T], id: (T) -> String) -> (loose: [T], grouped: [(group: MacGroup, items: [T])]) {
        let known = Set(groups.map(\.id))
        let loose = items.filter { member[id($0)].map { !known.contains($0) } ?? true }
        let grouped = groups.map { g in (group: g, items: items.filter { member[id($0)] == g.id }) }
        return (loose, grouped)
    }
}

/// Saves `MacGroups` when it changes.
@MainActor
final class MacGroupsStore: ObservableObject {
    static let key = "macs.groups"
    private let defaults: UserDefaults

    @Published var value: MacGroups { didSet { save() } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        value = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(MacGroups.self, from: $0) } ?? MacGroups()
    }

    private func save() {
        if value.groups.isEmpty && value.member.isEmpty { defaults.removeObject(forKey: Self.key); return }
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: Self.key) }
    }
}
