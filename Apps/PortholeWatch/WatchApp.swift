// SPDX-License-Identifier: Apache-2.0
// Open0 on Apple Watch: a remote for the iPhone app (docs/WATCH.md). Home, Request, Mac and Kill switch.

import SwiftUI

@main
struct Open0WatchApp: App {
    @StateObject private var model = WatchModel.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(model)
                .tint(model.state.accentColor)
                .task { model.start() }
        }
    }
}

extension WatchState {
    /// The iPhone app's accent, or nil for the Watch app's own.
    var accentColor: Color? {
        guard let a = accent, a.count == 6, let v = Int(a, radix: 16) else { return nil }
        return Color(red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255)
    }
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject private var model: WatchModel
    @State private var killing = false
    @State private var napping = false
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            TimelineView(.periodic(from: .now, by: 5)) { t in
                list(now: t.date)
            }
            .navigationTitle("Open0")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if model.state.sessionCount == 0 {
                        // Nothing to end. Held for a second, it shows a Mac having a nap (a surprise, see About).
                        Image(systemName: "stop.circle.fill").foregroundStyle(.red).opacity(0.4)
                            .onLongPressGesture(minimumDuration: 1) { napping = true }
                            .accessibilityLabel(Text("End every session"))
                            .accessibilityValue(Text("No one is connected."))
                    } else {
                        Button { killing = true } label: {
                            Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                        }
                        .accessibilityLabel(Text("End every session"))
                    }
                }
            }
            .sheet(isPresented: $napping) { SleepyMacView() }
            .navigationDestination(for: WatchRequest.self) { RequestView(request: $0) }
            .navigationDestination(for: WatchMac.ID.self) { MacView(id: $0) }
            .sheet(isPresented: $killing) { KillSwitchView() }
            #if DEBUG
            .onAppear(perform: openForScreenshots)
            #endif
            .alert(model.note ?? "", isPresented: Binding(get: { model.note != nil }, set: { if !$0 { model.note = nil } })) {
                Button("OK") { model.note = nil }
            }
        }
    }

    #if DEBUG
    /// `-screen request|pairing|mac|kill` with `-demo YES`: opens that screen, for screenshots.
    private func openForScreenshots() {
        let s = model.state
        switch UserDefaults.standard.string(forKey: "screen") {
        case "request": if let r = s.requests.first(where: { $0.kind == .confirm }) { path.append(r) }
        case "pairing": if let r = s.requests.first(where: { $0.kind == .pairing }) { path.append(r) }
        case "mac": if let m = s.macs.first { path.append(m.id) }
        case "kill": killing = true
        default: break
        }
    }
    #endif

    @ViewBuilder private func list(now: Date) -> some View {
        let pending = model.state.pending(now: now)
        List {
            if !pending.isEmpty {
                Section {
                    ForEach(pending) { r in
                        NavigationLink(value: r) { RequestRow(request: r) }
                            .listItemTint(.orange)
                    }
                }
            }
            Section {
                if model.state.macs.isEmpty {
                    Text("Add a computer in Open0 on your iPhone.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.state.macs) { m in
                    NavigationLink(value: m.id) { MacRow(mac: m) }
                }
            } footer: {
                if model.state.asOf != .distantPast, now.timeIntervalSince(model.state.asOf) > 120 {
                    Text("As of \(model.state.asOf, style: .time)")
                }
            }
        }
        .refreshable { await model.send(.refresh) }
    }
}

struct RequestRow: View {
    let request: WatchRequest

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: request.kind.symbol).font(.title3).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(request.title).font(.headline).lineLimit(2)
                HStack(spacing: 4) {
                    Text(request.macName).bold()
                    Text("·")
                    Text(timerInterval: Date()...request.expires, countsDown: true).monospacedDigit()
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct MacRow: View {
    let mac: WatchMac
    @Environment(\.accessibilityDifferentiateWithoutColor) private var noColor
    @ScaledMetric(relativeTo: .footnote) private var dotSize: CGFloat = 6

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: mac.mac.icon).font(.title3).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(mac.mac.name).font(.headline).lineLimit(1)
                status.font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var status: some View {
        HStack(spacing: 4) {
            // A shape as well as a color when colors shouldn't be the only cue.
            if noColor {
                Image(systemName: mark).foregroundStyle(dot).imageScale(.small)
            } else {
                Circle().fill(dot).frame(width: dotSize, height: dotSize)
            }
            if !mac.sessions.isEmpty {
                Text("\(mac.sessions.count) connected")
            } else if mac.online == true {
                Text("Online")
            } else if mac.online == false {
                Text("Not reachable")
            } else if let last = mac.mac.last {
                Text("Used \(last, format: .relative(presentation: .named))")
            } else {
                Text("Not known")
            }
        }
    }

    private var mark: String {
        mac.sessions.isEmpty ? (mac.online == true ? "circle" : "circle.dashed") : "checkmark.circle.fill"
    }

    private var dot: Color { mac.sessions.isEmpty ? (mac.online == true ? .green.opacity(0.5) : .gray) : .green }
}

extension WatchRequest.Kind {
    var symbol: String {
        switch self {
        case .consent: return "sparkles"
        case .confirm: return "hand.raised.fill"
        case .pairing: return "lock.shield"
        case .connect: return "person.crop.circle.badge.questionmark"
        }
    }
}

extension WatchRequest: Hashable {
    func hash(into h: inout Hasher) { h.combine(id) }

    var title: String {
        switch kind {
        case .consent: return String(localized: "\(from) asks for access")
        case .confirm: return String(localized: "\(from) asks")
        case .pairing: return String(localized: "\(from) wants to pair")
        case .connect: return String(localized: "\(from) wants to connect")
        }
    }
}
