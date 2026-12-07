// SPDX-License-Identifier: Apache-2.0
// Questions the Mac is waiting on, and the `approve` sessions of devices the person chose to answer them.
// The Mac's own panel stays: whichever answer comes first wins, and every other place is told it's closed.
// Which devices may listen is decided by HostServer before `attach`; this only fans out and collects.

import Foundation
import PortholeCore

final class ApprovalHub: @unchecked Sendable {
    /// At most this many devices listen at once; the oldest goes first.
    static let maxListeners = 8

    private struct Entry {
        var request: ApprovalRequest
        var deadline: Date
        var answer: @Sendable (Bool) -> Void
    }
    private struct Listener {
        var key: String
        var name: String
        var channel: MessageChannel
        var since: Date
    }

    private let lock = NSLock()
    private var pending: [String: Entry] = [:]
    private var order: [String] = []
    private var listeners: [UUID: Listener] = [:]

    /// A new question, and the keys of listening devices. The host uses it to decide whom to push to.
    var onOpened: (@Sendable (ApprovalRequest, Set<String>) -> Void)?
    /// A device answered: what, by whom (its name), and the answer. For the log.
    var onAnswered: (@Sendable (ApprovalRequest, String, Bool) -> Void)?
    /// A question is no longer waiting, however it ended. The Mac app closes its panel.
    var onClosed: (@Sendable (String) -> Void)?

    // MARK: Questions

    /// Starts waiting. `answer` is how a device's answer reaches whoever asked; the asker calls `close` once it has
    /// its answer from anywhere, the Mac included.
    func open(_ request: ApprovalRequest, deadline: Date, answer: @escaping @Sendable (Bool) -> Void) {
        let r = request.checked
        let (channels, keys) = lock.withLock { () -> ([MessageChannel], Set<String>) in
            pending[r.id] = Entry(request: r, deadline: deadline, answer: answer)
            order.removeAll { $0 == r.id }
            order.append(r.id)
            return (listeners.values.map(\.channel), Set(listeners.values.map(\.key)))
        }
        let now = Date()
        for c in channels { c.send(.approvalPending, json: Self.timed(r, deadline: deadline, now: now)) }
        onOpened?(r, keys)
    }

    /// The question isn't waiting any more. Repeats do nothing.
    func close(_ id: String) {
        guard let channels = lock.withLock({ take(id) }) else { return }
        announceClosed(id, to: channels, yours: nil)
    }

    /// Removes a waiting question. Call with the lock held. Nil when it had already ended.
    private func take(_ id: String) -> [(UUID, MessageChannel)]? {
        guard pending.removeValue(forKey: id) != nil else { return nil }
        order.removeAll { $0 == id }
        return listeners.map { ($0.key, $0.value.channel) }
    }

    private func announceClosed(_ id: String, to channels: [(UUID, MessageChannel)], yours: UUID?) {
        for (lid, c) in channels { c.send(.approvalClosed, json: ApprovalClosed(id: id, yours: lid == yours ? true : nil)) }
        onClosed?(id)
    }

    /// A device's answer. False when the question had already ended. The check and the removal happen under one
    /// lock, so of two answers arriving together exactly one is taken.
    @discardableResult
    func answer(_ a: ApprovalAnswer, from listener: UUID) -> Bool {
        let found = lock.withLock { () -> (Entry, String, [(UUID, MessageChannel)])? in
            guard let l = listeners[listener], let e = pending[a.id], e.deadline > Date(), let channels = take(a.id) else { return nil }
            return (e, l.name, channels)
        }
        guard let (entry, name, channels) = found else { return false }
        announceClosed(a.id, to: channels, yours: listener)
        onAnswered?(entry.request, name, a.allow)
        entry.answer(a.allow)
        return true
    }

    var waiting: [ApprovalRequest] {
        lock.withLock { order.compactMap { pending[$0]?.request } }
    }

    // MARK: Devices

    /// A device that may answer starts listening; it is sent everything waiting now.
    /// A device has one listener: a newer connection replaces an older one.
    func attach(key: String, name: String, channel: MessageChannel) -> UUID {
        let id = UUID()
        let (dropped, now) = lock.withLock { () -> ([MessageChannel], [(ApprovalRequest, Date)]) in
            var dropped = listeners.filter { $0.value.key == key }.map(\.key)
            listeners[id] = Listener(key: key, name: name, channel: channel, since: Date())
            while listeners.count > Self.maxListeners, let oldest = listeners.min(by: { $0.value.since < $1.value.since })?.key {
                dropped.append(oldest)
                listeners[oldest] = nil
            }
            let channels = dropped.compactMap { listeners.removeValue(forKey: $0)?.channel }
            return (channels, order.compactMap { pending[$0].map { ($0.request, $0.deadline) } })
        }
        dropped.forEach { $0.close() }
        let t = Date()
        for (r, deadline) in now { channel.send(.approvalPending, json: Self.timed(r, deadline: deadline, now: t)) }
        return id
    }

    func detach(_ id: UUID) {
        lock.withLock { _ = listeners.removeValue(forKey: id) }
    }

    /// Ends the sessions of devices that may no longer answer (removed, or switched off on the Mac).
    func detach(keys matching: (String) -> Bool) {
        let gone = lock.withLock { () -> [MessageChannel] in
            let ids = listeners.filter { matching($0.value.key) }.map(\.key)
            return ids.compactMap { listeners.removeValue(forKey: $0)?.channel }
        }
        gone.forEach { $0.close() }
    }

    func isListening(_ key: String) -> Bool { lock.withLock { listeners.values.contains { $0.key == key } } }
    var listenerCount: Int { lock.withLock { listeners.count } }

    private static func timed(_ r: ApprovalRequest, deadline: Date, now: Date) -> ApprovalRequest {
        var t = r
        t.secondsLeft = max(0, Int(deadline.timeIntervalSince(now).rounded(.down)))
        return t
    }
}
