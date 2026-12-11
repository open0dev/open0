// SPDX-License-Identifier: Apache-2.0
// The iPhone's side of the Apple Watch app (docs/WATCH.md). The Watch never reaches a Mac: it asks this app,
// which acts and says what really happened. Only names, kinds, times and pending requests cross;
// never an address, key, secret, pairing link or password.

import Foundation
import PortholeCore
import WatchConnectivity

@MainActor
final class WatchBridge: NSObject, ObservableObject {
    static let shared = WatchBridge()
    /// "Answer from Apple Watch". Off: the Watch only shows.
    static let answersKey = "watchAnswers"
    static var answers: Bool { UserDefaults.standard.object(forKey: answersKey) as? Bool ?? true }

    @Published private(set) var paired = false

    private struct Live {
        var macID: String
        var kind: SessionKind
        var since: Date
        var stop: () -> Void
    }
    private var macs: [ListedMac] = []
    /// This iPhone's own open sessions, by id.
    private var live: [String: Live] = [:]
    /// Questions a Mac is waiting on, from the `approve` sessions (`Approvals.listener`, docs/PROTOCOL.md).
    private var requests: [WatchRequest] = []
    /// From the status lights: true when the Mac answered, false when it couldn't be reached.
    private var online: [String: Bool] = [:]
    /// Asks every Mac whether it's on (`HostsModel.refreshStatus`); set by the app.
    var refreshMacs: (() -> Void)?
    /// Sends an answer to the Mac that asked; true once the Mac took it. Set by `Approvals`.
    var answerHandler: ((WatchRequest, Bool) async -> Bool)?

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: What the app tells the bridge

    func update(_ hosts: [PairedHost]) {
        let new = hosts.filter { !$0.needsPairing && $0.id != DemoMac.id && $0.oneTime != true }.map {
            ListedMac(id: $0.id, name: $0.name, terminal: $0.noTerminal != true, last: $0.lastConnected, symbol: $0.device?.symbol)
        }
        guard new != macs else { return }
        macs = new
        publish()
    }

    func statuses(_ all: [String: MacStatus]) {
        var new = online.filter { all[$0.key] != nil }
        for (id, st) in all {
            switch st {
            case .ready, .noAccess: new[id] = true
            case .off: new[id] = false
            case .checking: break
            }
        }
        guard new != online else { return }
        online = new
        publish()
    }

    func began(_ id: String, mac: String, kind: SessionKind, stop: @escaping () -> Void) {
        guard mac != DemoMac.id else { return }
        live[id] = Live(macID: mac, kind: kind, since: live[id]?.since ?? Date(), stop: stop)
        publish()
    }

    func ended(_ id: String) {
        guard live.removeValue(forKey: id) != nil else { return }
        publish()
    }

    /// For the `approve` session: show a question on the Watch until it's answered or expires.
    func ask(_ r: WatchRequest) {
        requests.removeAll { $0.id == r.id || $0.expires <= Date() }
        requests.append(r)
        publish()
    }

    func settled(_ id: String) {
        requests.removeAll { $0.id == id }
        publish()
    }

    func settingChanged() { publish() }

    // MARK: State

    var state: WatchState {
        let now = Date()
        let watchMacs = macs.map { m in
            let mine = live.filter { $0.value.macID == m.id }.sorted { $0.value.since < $1.value.since }
            let sessions = mine.map { WatchSession(id: $0.key, peer: String(localized: "This iPhone"), kind: $0.value.kind == .terminal ? .terminal : .screen,
                                                   since: $0.value.since, here: true) }
            return WatchMac(mac: m, online: mine.isEmpty ? online[m.id] : true, sessions: sessions)
        }
        let t = Theme.current
        return WatchState(macs: watchMacs, requests: requests.filter { $0.expires > now }, asOf: now, answers: Self.answers,
                          accent: t == .green ? nil : t.rgb.dark.string)
    }

    private func publish() {
        let s = WCSession.default
        guard WCSession.isSupported(), s.activationState == .activated, s.isPaired, s.isWatchAppInstalled,
              let data = WatchWire.encode(Premium.shared.keepsExtras ? state : locked) else { return }
        try? s.updateApplicationContext([WatchWire.stateKey: data])
    }

    // MARK: Commands from the Watch

    /// Without Premium the Watch shows nothing and does nothing.
    private var locked: WatchState { WatchState(macs: [], requests: [], asOf: Date(), answers: Self.answers, accent: nil) }

    func handle(_ c: WatchCommand) async -> WatchReply {
        guard Premium.shared.keepsExtras else {
            return WatchReply(ok: false, message: String(localized: "Apple Watch is part of Open0 Premium. Get it in Open0 on your iPhone."), state: locked)
        }
        switch c {
        case .refresh:
            refreshMacs?()      // new lights arrive later as a new state
            return WatchReply(ok: true, state: state)

        case .answer(let id, let allow):
            guard Self.answers else {
                return reply(false, String(localized: "Answers from Apple Watch are off in Open0 on your iPhone."))
            }
            guard let r = requests.first(where: { $0.id == id }), r.expires > Date() else {
                settled(id)
                return reply(false, String(localized: "This request has ended."))
            }
            guard let send = answerHandler else {
                return reply(false, String(localized: "Update Open0 on this computer to answer from your Watch."))
            }
            let took = await send(r, allow)
            settled(id)
            if !took { return reply(false, String(localized: "\(r.macName) didn't take the answer. It may have timed out.")) }
            return reply(true, allow ? String(localized: "Allowed.") : String(localized: "Denied."))

        case .disconnect(_, let session):
            guard let l = live.removeValue(forKey: session) else {
                return reply(false, String(localized: "Update Open0 on this computer to disconnect other devices from your Watch."))
            }
            l.stop()
            return reply(true, String(localized: "Disconnected."))

        case .stopAI:
            return reply(false, String(localized: "Update Open0 on this computer to stop AI apps from your Watch."))

        case .endAll(let pause):
            let n = live.count
            live.values.forEach { $0.stop() }
            live.removeAll()
            var text = n == 1 ? String(localized: "Ended this iPhone's session.") : String(localized: "Ended this iPhone's \(n) sessions.")
            if n == 0 { text = String(localized: "This iPhone had no sessions open.") }
            // Other devices' sessions and the pause need the Mac's `endAll` (docs/WATCH.md); never claim more than happened.
            text += " " + (pause != nil ? String(localized: "Other devices and the pause need Open0 on your computers to be updated.")
                                        : String(localized: "Other devices need Open0 on your computers to be updated."))
            return reply(n > 0, text)
        }
    }

    private func reply(_ ok: Bool, _ message: String?) -> WatchReply { WatchReply(ok: ok, message: message, state: state) }
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let paired = session.isPaired
        Task { @MainActor in
            self.paired = paired
            self.publish()
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let paired = session.isPaired
        Task { @MainActor in
            self.paired = paired
            self.publish()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { WCSession.default.activate() }   // the person switched Watches

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let command = WatchWire.decode(WatchCommand.self, message[WatchWire.commandKey])
        Task { @MainActor in
            var r = WatchReply(ok: false, message: String(localized: "Update Open0 on your iPhone."))
            if let command { r = await self.handle(command) }
            replyHandler([WatchWire.replyKey: WatchWire.encode(r) ?? Data()])
        }
    }
}
