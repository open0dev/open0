// SPDX-License-Identifier: Apache-2.0
// The Watch's side of WatchConnectivity: keeps what the iPhone last sent and asks it to act.
// Holds no secrets (docs/WATCH.md): only names, kinds, times and pending requests.

import Foundation
import LocalAuthentication
import WatchConnectivity

@MainActor
final class WatchModel: NSObject, ObservableObject {
    static let shared = WatchModel()

    @Published private(set) var state: WatchState
    @Published private(set) var reachable = false
    /// What the last action really did, shown once.
    @Published var note: String?
    private let demo: Bool
    private static let savedKey = "state.v1"

    private override init() {
        let saved = WatchWire.decode(WatchState.self, UserDefaults.standard.data(forKey: Self.savedKey)) ?? WatchState()
        #if DEBUG
        demo = UserDefaults.standard.bool(forKey: "demo")
        state = demo ? WatchDemo.state() : saved
        #else
        demo = false
        state = saved
        #endif
        super.init()
    }

    func start() {
        guard !demo, WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Asks the iPhone; says plainly when it can't be reached.
    @discardableResult
    func send(_ command: WatchCommand) async -> Bool {
        if demo { return demoAnswer(command) }
        let s = WCSession.default
        guard s.activationState == .activated, s.isReachable, let data = WatchWire.encode(command) else {
            if command != .refresh { note = String(localized: "Your iPhone isn't reachable. Answer on your iPhone or computer.") }
            return false
        }
        let reply: WatchReply? = await withCheckedContinuation { c in
            // WatchConnectivity can report an error and still deliver the reply later: answer once.
            let once = Once()
            s.sendMessage([WatchWire.commandKey: data], replyHandler: { r in
                if once.first() { c.resume(returning: WatchWire.decode(WatchReply.self, r[WatchWire.replyKey])) }
            }, errorHandler: { _ in if once.first() { c.resume(returning: nil) } })
        }
        guard let reply else {
            if command != .refresh { note = String(localized: "Your iPhone didn't answer. Try again, or answer on your iPhone or computer.") }
            return false
        }
        if let st = reply.state { take(st) }
        if let m = reply.message { note = m }
        return reply.ok
    }

    private func take(_ new: WatchState) {
        guard new.asOf >= state.asOf || new.asOf == .distantPast else { return }
        state = new
        if let d = WatchWire.encode(new) { UserDefaults.standard.set(d, forKey: Self.savedKey) }
        #if DEBUG
        answerForTesting()
        #endif
    }

    #if DEBUG
    private var answeredForTesting: Set<String> = []
    /// `-answerFirst deny|allow` (DEBUG builds): answers each new request after 8 seconds through the same path as
    /// the Request screen's buttons, for simulator runs where nobody can tap. Allow still needs `WristCheck`.
    private func answerForTesting() {
        guard let how = UserDefaults.standard.string(forKey: "answerFirst"), let r = state.pending().first,
              answeredForTesting.insert(r.id).inserted else { return }
        Task {
            try? await Task.sleep(for: .seconds(8))
            let allow = how == "allow"
            if allow, !(await WristCheck.confirm()) { note = String(localized: "Unlock your Watch and wear it to allow."); return }
            // Tries again while the request waits and the iPhone isn't reachable yet.
            for attempt in 1...20 {
                let ok = await send(.answer(request: r.id, allow: allow))
                NSLog("answerFirst: attempt \(attempt) reachable=\(WCSession.default.isReachable) ok=\(ok) note=\(note ?? "-")")
                if ok || !state.pending().contains(where: { $0.id == r.id }) { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
    #endif

    // MARK: Demo (DEBUG builds, `-demo YES`): screenshots and the simulator without an iPhone

    private func demoAnswer(_ c: WatchCommand) -> Bool {
        var s = state
        switch c {
        case .refresh: break
        case .answer(let id, let allow):
            s.requests.removeAll { $0.id == id }
            note = allow ? String(localized: "Allowed.") : String(localized: "Denied.")
        case .disconnect(let mac, let session):
            if let i = s.macs.firstIndex(where: { $0.id == mac }) { s.macs[i].sessions.removeAll { $0.id == session } }
            note = String(localized: "Disconnected.")
        case .stopAI(let mac):
            if let i = s.macs.firstIndex(where: { $0.id == mac }) { s.macs[i].sessions.removeAll { $0.kind == .ai } }
            note = String(localized: "Stopped.")
        case .endAll:
            let n = s.sessionCount, m = s.macsWithSessions
            for i in s.macs.indices { s.macs[i].sessions = [] }
            note = String(AttributedString(localized: "Ended ^[\(n) session](inflect: true) on ^[\(m) computer](inflect: true).").characters)
        }
        s.asOf = Date()
        state = s
        return true
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let context = session.receivedApplicationContext[WatchWire.stateKey]
        let reachable = session.isReachable
        Task { @MainActor in
            if let st = WatchWire.decode(WatchState.self, context) { self.take(st) }
            self.reachable = reachable
            if reachable { await self.send(.refresh) }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in self.reachable = reachable }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let data = context[WatchWire.stateKey]
        Task { @MainActor in if let st = WatchWire.decode(WatchState.self, data) { self.take(st) } }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let data = message[WatchWire.stateKey]
        Task { @MainActor in if let st = WatchWire.decode(WatchState.self, data) { self.take(st) } }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// Allow needs an unlocked Watch on the wrist, checked at the tap. No, Stop and Disconnect never ask.
enum WristCheck {
    static var available: Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "demo") { return true }
        #endif
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithWristDetection, error: nil)
    }

    static func confirm() async -> Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "demo") { return true }
        #endif
        let c = LAContext()
        return (try? await c.evaluatePolicy(.deviceOwnerAuthenticationWithWristDetection,
                                            localizedReason: String(localized: "Allow this request"))) ?? false
    }
}

#if DEBUG
enum WatchDemo {
    static func state() -> WatchState {
        let now = Date()
        func mac(_ id: String, _ name: String, _ symbol: String, _ online: Bool?, _ sessions: [WatchSession], last: TimeInterval) -> WatchMac {
            WatchMac(mac: ListedMac(id: id, name: name, terminal: true, last: now.addingTimeInterval(-last), symbol: symbol), online: online, sessions: sessions)
        }
        return WatchState(
            macs: [
                mac("studio", "Studio", "macstudio", true, [
                    WatchSession(id: "s1", peer: "iPad Pro", kind: .screen, since: now.addingTimeInterval(-1500)),
                    WatchSession(id: "s2", peer: "Claude", kind: .ai, since: now.addingTimeInterval(-300)),
                ], last: 60),
                mac("book", "MacBook", "macbook", true, [], last: 3600),
                mac("mini", "Mini", "macmini", nil, [], last: 86400),
            ],
            requests: [
                WatchRequest(id: "r1", kind: .confirm, macID: "studio", macName: "Studio", from: "Claude",
                             text: "Press Send in Mail", expires: now.addingTimeInterval(102)),
                WatchRequest(id: "r2", kind: .pairing, macID: "book", macName: "MacBook", from: "iPad mini",
                             text: "Wants to control this Mac", code: "4821", expires: now.addingTimeInterval(80)),
            ],
            asOf: now)
    }
}
#endif
