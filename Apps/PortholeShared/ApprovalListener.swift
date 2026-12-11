// SPDX-License-Identifier: Apache-2.0
// Keeps an `approve` session open to each Mac while the app is in front, so the Mac's questions (a new device,
// an AI app asking for access, `ask_person`) can be answered here. Control messages only: no video, no input.
// See docs/PROTOCOL.md › Approve sessions.

import Foundation
import PortholeCore

/// A question one Mac is waiting on.
struct PendingApproval: Identifiable, Equatable, Sendable {
    var hostID: String
    var hostName: String
    var request: ApprovalRequest
    var expires: Date
    /// Unique across Macs.
    var id: String { "\(hostID)/\(request.id)" }
}

@MainActor
final class ApprovalListener: ObservableObject {
    enum Link: Equatable {
        case connecting
        case listening
        /// The Mac's person hasn't chosen this device (or this Mac is too old). Tried again now and then.
        case notAsked
        case offline
    }

    @Published private(set) var pending: [PendingApproval] = []
    @Published private(set) var links: [String: Link] = [:]
    /// A question arrived or ended. The iOS app tells the Watch.
    var onChange: ((_ added: [PendingApproval], _ removed: [String]) -> Void)?
    /// A push grant for this Mac, if push is on. Sent so the Mac can call for attention while this app is closed.
    var pushGrant: ((String) async -> PushGrant?)?

    private var tasks: [String: Task<Void, Never>] = [:]
    private var hosts: [String: PairedHost] = [:]
    private var channels: [String: MessageChannel] = [:]
    private var answers: [String: CheckedContinuation<Bool, Never>] = [:]
    /// When a Mac that hadn't allowed this device was last asked again early.
    private var askedAgain: [String: Date] = [:]

    static let pingEvery: Duration = .seconds(20)

    /// Listens to these Macs and stops listening to any other. `active` false stops all: iOS keeps nothing open
    /// in the background.
    func sync(_ all: [PairedHost], active: Bool) {
        let wanted = active ? all.filter(Self.canListen) : []
        let ids = Set(wanted.map(\.id))
        for id in tasks.keys where !ids.contains(id) { stop(id) }
        for h in wanted {
            let changed = hosts[h.id].map { $0.routes != h.routes || $0.deviceSecret != h.deviceSecret || $0.hostKey != h.hostKey } ?? true
            hosts[h.id] = h
            // A Mac that said no may have allowed this device since: ask again, but not on every change to the
            // list (each session that connects makes one).
            let askAgain = links[h.id] == .notAsked && askedAgain[h.id].map { Date().timeIntervalSince($0) > 60 } ?? true
            if askAgain { askedAgain[h.id] = Date() }
            if tasks[h.id] == nil || changed || askAgain {
                stop(h.id)
                start(h)
            }
        }
    }

    static func canListen(_ h: PairedHost) -> Bool {
        !h.needsPairing && h.oneTime != true && h.id != "demo"
    }

    func stopAll() { tasks.keys.forEach(stop) }

    private func stop(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        channels.removeValue(forKey: id)?.close()
        links[id] = nil
        dropPending(host: id)
    }

    private func start(_ host: PairedHost) {
        links[host.id] = .connecting
        tasks[host.id] = Task { [weak self] in
            var delay = 5.0
            while !Task.isCancelled {
                guard let self else { return }
                let wait = await self.listen(host)
                guard !Task.isCancelled else { return }
                // Asked again quickly after a session that worked; slower each time it fails.
                let seconds = wait ?? delay
                delay = wait == nil ? min(delay * 2, 300) : 5
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    /// One connection, until it ends. Returns how long to wait before the next try, or nil for the usual backoff.
    private func listen(_ host: PairedHost) async -> Double? {
        let s: OpenedSession
        do {
            s = try await Connector.connect(host, kind: .approve)
        } catch ConnectorError.notAsked, ConnectorError.notAllowed, ConnectorError.removed {
            links[host.id] = .notAsked
            return 600
        } catch WireError.closed {
            // A Mac from before approve sessions closes without a word.
            links[host.id] = .notAsked
            return 1800
        } catch {
            links[host.id] = .offline
            return nil
        }
        if Task.isCancelled { s.channel.close(); if let c = s.tailcatClient { await TailcatClients.shared.release(c) }; return nil }
        channels[host.id] = s.channel
        links[host.id] = .listening
        if s.authOK.acceptsPush == true, let g = await pushGrant?(host.id) { s.channel.send(.pushGrant, json: g) }
        let pinger = Task { [channel = s.channel] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingEvery)
                channel.send(.ping, json: Ping(t: Ping.nowMicros()))
            }
        }
        defer { pinger.cancel() }
        let name = host.name
        do {
            while !Task.isCancelled {
                let frame = try await s.channel.nextFrame()
                switch frame.type {
                case .approvalPending:
                    guard let r = try? frame.decodeJSON(ApprovalRequest.self).checked else { continue }
                    add(PendingApproval(hostID: host.id, hostName: name, request: r,
                                        expires: Date().addingTimeInterval(TimeInterval(r.secondsLeft))))
                case .approvalClosed:
                    guard let c = try? frame.decodeJSON(ApprovalClosed.self) else { continue }
                    let id = "\(host.id)/\(c.id)"
                    answers.removeValue(forKey: id)?.resume(returning: c.yours == true)
                    remove(id)
                default: break
                }
            }
        } catch {}
        s.channel.close()
        if let c = s.tailcatClient { await TailcatClients.shared.release(c) }
        if channels[host.id] === s.channel { channels[host.id] = nil }
        dropPending(host: host.id)
        guard !Task.isCancelled else { return nil }
        links[host.id] = .connecting
        return 3
    }

    // MARK: Questions

    private func add(_ p: PendingApproval) {
        guard p.expires > Date() else { return }
        pending.removeAll { $0.id == p.id || $0.expires <= Date() }
        pending.append(p)
        pending.sort { $0.expires < $1.expires }
        onChange?([p], [])
        let id = p.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, p.expires.timeIntervalSinceNow) + 1))
            self?.remove(id)
        }
    }

    private func remove(_ id: String) {
        guard pending.contains(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        answers.removeValue(forKey: id)?.resume(returning: false)
        onChange?([], [id])
    }

    private func dropPending(host: String) {
        let gone = pending.filter { $0.hostID == host }.map(\.id)
        gone.forEach(remove)
    }

    /// Sends an answer. True once the Mac says this answer was the one it took; false if someone answered first,
    /// time ran out or the Mac can't be reached.
    func answer(_ id: String, allow: Bool) async -> Bool {
        guard let p = pending.first(where: { $0.id == id }), p.expires > Date(),
              let channel = channels[p.hostID], channel.send(.approvalAnswer, json: ApprovalAnswer(id: p.request.id, allow: allow))
        else {
            remove(id)
            return false
        }
        answers.removeValue(forKey: id)?.resume(returning: false)
        return await withCheckedContinuation { c in
            answers[id] = c
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.answers.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }
}

extension PendingApproval {
    /// One line on what is asked, made here from the request's fields.
    var title: String {
        switch request.kind {
        case .device: return String(localized: "\(request.from) wants to use \(hostName)")
        case .aiAccess: return String(localized: "\(request.from) wants to \(scopePhrase) on \(hostName)")
        case .question: return String(localized: "\(request.from) on \(hostName) asks")
        }
    }

    var detail: String {
        switch request.kind {
        case .device:
            return String(localized: "It's on your tailnet but hasn't used this computer before. If you allow it, it can see and control the computer until you remove it there.")
        case .aiAccess:
            return String(localized: "An AI app on the Mac asked Open0. Allowing here lets it this time only; Always Allow is only on the Mac.")
        case .question:
            return request.question ?? ""
        }
    }

    var scopePhrase: String {
        switch request.scope {
        case "see": return String(localized: "see the screen")
        case "control": return String(localized: "use the mouse and keyboard")
        case "clipboard": return String(localized: "use the clipboard")
        default: return String(localized: "use the computer")
        }
    }

    var allowLabel: String { request.kind == .question ? String(localized: "Yes") : String(localized: "Allow") }
    var denyLabel: String { request.kind == .question ? String(localized: "No") : String(localized: "Don't Allow") }
}
