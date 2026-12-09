// SPDX-License-Identifier: Apache-2.0
// Past sessions from this device: when, how long, how good, and which way. Kept on this device only.

import Foundation
import PortholeCore
import SwiftUI

struct ConnectionEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var hostID: String
    var startedAt: Date
    var seconds: Int
    /// "Tailscale" or "Tailcat".
    var route: String
    /// "screen" or "terminal".
    var kind: String
    var averageFPS: Double?
    var averageLatencyMs: Double?
}

enum ConnectionHistory {
    private static let key = "connectionHistory"
    static let keep = 300

    static func all() -> [ConnectionEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([ConnectionEntry].self, from: data) else { return [] }
        return list
    }

    static func entries(for hostID: String) -> [ConnectionEntry] { all().filter { $0.hostID == hostID } }

    static func add(_ entry: ConnectionEntry) {
        guard entry.seconds > 0 else { return }
        var list = all()
        list.insert(entry, at: 0)
        if list.count > keep { list.removeLast(list.count - keep) }
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func forget(hostID: String) {
        let list = all().filter { $0.hostID != hostID }
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
    }
}

/// One line per session, newest first.
struct ConnectionHistoryList: View {
    let entries: [ConnectionEntry]

    var body: some View {
        if entries.isEmpty {
            Text("No sessions yet.").foregroundStyle(.secondary)
        } else {
            ForEach(entries.prefix(50)) { e in HistoryRow(entry: e) }
        }
    }
}

struct HistoryRow: View {
    let entry: ConnectionEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(entry.startedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                Spacer()
                Text(Duration.seconds(entry.seconds), format: .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
                    .monospacedDigit()
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = [entry.kind == "terminal" ? String(localized: "Terminal") : String(localized: "Screen"), ConnectionMode.label(stored: entry.route)]
        if let fps = entry.averageFPS { parts.append(String(localized: "\(Int(fps.rounded())) fps")) }
        if let ms = entry.averageLatencyMs { parts.append(String(localized: "\(Int(ms.rounded())) ms")) }
        if let q = quality { parts.append(q) }
        return parts.joined(separator: " · ")
    }

    /// A word for how it felt, from the delay and smoothness.
    private var quality: String? {
        guard let ms = entry.averageLatencyMs else { return nil }
        let fps = entry.averageFPS ?? 30
        if ms < 60 && fps >= 40 { return String(localized: "Excellent") }
        if ms < 120 && fps >= 20 { return String(localized: "Good") }
        return String(localized: "Poor")
    }
}
