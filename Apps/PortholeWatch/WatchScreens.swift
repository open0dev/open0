// SPDX-License-Identifier: Apache-2.0
// Request, Mac and Kill switch. Saying no is one tap; Allow needs an unlocked Watch on the wrist.

import SwiftUI
import WatchKit

// MARK: - Request

struct RequestView: View {
    let request: WatchRequest
    @EnvironmentObject private var model: WatchModel
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ProgressView(timerInterval: Date()...request.expires, countsDown: true) { EmptyView() } currentValueLabel: {
                        Text(timerInterval: Date()...request.expires, countsDown: true).monospacedDigit()
                    }
                    .progressViewStyle(.circular)
                    .tint(.orange)
                    Spacer()
                }
                if let code = request.code {
                    Text(code).font(.system(.title, design: .monospaced).weight(.bold)).lineLimit(1).minimumScaleFactor(0.5).frame(maxWidth: .infinity)
                        .accessibilityLabel(Text(code.map(String.init).joined(separator: " ")))
                    Text("Allow only if your device shows the same code.").font(.footnote).foregroundStyle(.secondary)
                }
                Text(request.title).font(.headline)
                Text(request.text)
                Text("on \(Text(request.macName).bold())").foregroundStyle(.secondary)
                if !model.state.answers {
                    Text("Answers from Apple Watch are off in Open0 on your iPhone.").font(.footnote).foregroundStyle(.secondary)
                } else if !WristCheck.available {
                    Text("Answer on your iPhone or computer. Allow needs a passcode on this Watch.").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .toolbar {
            if model.state.answers {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button(role: .destructive) { answer(false) } label: { Text("Deny") }
                        .handGestureShortcut(.primaryAction)     // Double Tap may only say no
                        .disabled(busy)
                    Spacer()
                    if WristCheck.available {
                        Button { answer(true) } label: { Text("Allow") }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .disabled(busy)
                    }
                }
            }
        }
    }

    private func answer(_ allow: Bool) {
        busy = true
        Task {
            defer { busy = false }
            if allow {
                guard await WristCheck.confirm() else {
                    model.note = String(localized: "Unlock your Watch and wear it to allow.")
                    return
                }
            }
            if await model.send(.answer(request: request.id, allow: allow)) { dismiss() }
        }
    }
}

// MARK: - Mac

struct MacView: View {
    let id: String
    @EnvironmentObject private var model: WatchModel

    var body: some View {
        let mac = model.state.macs.first { $0.id == id }
        List {
            if let mac {
                if mac.sessions.isEmpty {
                    Text("No one is connected.").foregroundStyle(.secondary)
                }
                ForEach(mac.sessions) { s in
                    HStack {
                        SessionRow(session: s)
                        Spacer(minLength: 4)
                        Button { Task { await model.send(.disconnect(mac: id, session: s.id)) } } label: {
                            Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Disconnect"))
                    }
                    .swipeActions {
                        Button(role: .destructive) { Task { await model.send(.disconnect(mac: id, session: s.id)) } } label: {
                            Label("Disconnect", systemImage: "xmark")
                        }
                    }
                }
                if mac.sessions.contains(where: { $0.kind == .ai }) {
                    Button(role: .destructive) { Task { await model.send(.stopAI(mac: id)) } } label: {
                        Label("Stop AI", systemImage: "stop.fill")
                    }
                    .handGestureShortcut(.primaryAction)
                }
            }
        }
        .navigationTitle(mac?.mac.name ?? "")
    }
}

struct SessionRow: View {
    let session: WatchSession

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(session.kind == .ai ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
            VStack(alignment: .leading, spacing: 2) {
                Text(session.here ? String(localized: "This iPhone") : session.peer).font(.headline).lineLimit(1)
                Text("\(kind) · since \(session.since, style: .time)").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Swipe to disconnect"))
    }

    private var symbol: String {
        switch session.kind {
        case .screen: return "display"
        case .terminal: return "terminal"
        case .ai: return "sparkles"
        }
    }

    private var kind: String {
        switch session.kind {
        case .screen: return String(localized: "Screen")
        case .terminal: return String(localized: "Terminal")
        case .ai: return String(localized: "AI")
        }
    }
}

// MARK: - Kill switch

struct KillSwitchView: View {
    @EnvironmentObject private var model: WatchModel
    @Environment(\.dismiss) private var dismiss
    @State private var pause = false
    @State private var busy = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("End every session?").font(.headline)
                Text("^[\(model.state.macsWithSessions) computer](inflect: true) · ^[\(model.state.sessionCount) session](inflect: true)").foregroundStyle(.secondary)
                Toggle("Pause access for 1 hour", isOn: $pause)
                Button(role: .destructive) { end() } label: { Text("End").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .handGestureShortcut(.primaryAction)      // only takes access away
                    .disabled(busy)
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }

    private func end() {
        busy = true
        Task {
            await model.send(.endAll(pauseMinutes: pause ? 60 : nil))
            busy = false
            dismiss()
        }
    }
}

// MARK: - A surprise

/// Long-press the kill switch with no one connected: a Mac yawns, a few z's drift up, and it closes itself.
struct SleepyMacView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var still
    /// Grows with the text, like everything else here.
    @ScaledMetric(relativeTo: .headline) private var unit: CGFloat = 1
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(paused: still)) { t in
            let s = t.date.timeIntervalSince(start)
            VStack(spacing: 8) {
                ZStack {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 54 * unit))
                        .foregroundStyle(.tint)
                        // A slow breath, and one big yawn near the start.
                        .scaleEffect(still ? 1 : 1 + 0.03 * sin(s * 2) + yawn(s))
                    ForEach(0..<3, id: \.self) { i in
                        let phase = (s * 0.5 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                        Text(verbatim: "z")
                            .font(.system(size: (12 + 8 * phase) * unit, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .opacity(still ? (i == 0 ? 1 : 0) : 1 - phase)
                            .offset(x: (30 + 12 * phase) * unit, y: (-24 - 40 * phase) * unit)
                    }
                }
                .frame(height: 100 * unit)
                Text("All quiet.").font(.headline)
                Text("No one is connected, so your computers are having a nap.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)
        }
        .onTapGesture { dismiss() }
        .task {
            WKInterfaceDevice.current().play(.click)
            // A tap already closed it when the sleep is cancelled.
            guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            dismiss()
        }
    }

    private func yawn(_ s: Double) -> Double {
        guard s > 0.6, s < 2.2 else { return 0 }
        return 0.12 * sin((s - 0.6) / 1.6 * .pi)
    }
}
