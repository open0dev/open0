// SPDX-License-Identifier: Apache-2.0
// Windows Open0 keeps out of its own screen capture: the call window, so the phone never sees its own face in a loop.

import Foundation

public final class CaptureExclusions: @unchecked Sendable {
    public static let shared = CaptureExclusions()

    public final class Token: @unchecked Sendable {
        fileprivate let id = UUID()
        fileprivate weak var owner: CaptureExclusions?
        deinit { owner?.remove(id) }
    }

    private let lock = NSLock()
    private var ids: Set<UInt32> = []
    private var observers: [UUID: @Sendable () async -> Void] = [:]

    public var windowIDs: Set<UInt32> { lock.withLock { ids } }

    /// Leaves this window (`NSWindow.windowNumber`) out of every capture, starting with the running ones. Returns once
    /// every running capture has applied it: show the window only then, so no frame ever has it.
    public func exclude(_ windowID: UInt32) async {
        let list = change { $0.insert(windowID) }
        await withTaskGroup(of: Void.self) { g in list.forEach { body in g.addTask { await body() } } }
    }

    public func include(_ windowID: UInt32) {
        let list = change { $0.remove(windowID) }
        list.forEach { body in Task { await body() } }
    }

    /// Applies the list again (a window just shown, which the capture may not have known about before).
    public func reapply() async {
        let list = lock.withLock { Array(observers.values) }
        await withTaskGroup(of: Void.self) { g in list.forEach { body in g.addTask { await body() } } }
    }

    /// The observers to run, empty when nothing changed.
    private func change(_ body: (inout Set<UInt32>) -> Void) -> [@Sendable () async -> Void] {
        lock.withLock {
            let before = ids
            body(&ids)
            return before != ids ? Array(observers.values) : []
        }
    }

    /// Called after every change while the token lives; returns once the change is applied.
    func observe(_ body: @escaping @Sendable () async -> Void) -> Token {
        let t = Token()
        t.owner = self
        lock.withLock { observers[t.id] = body }
        return t
    }

    private func remove(_ id: UUID) { lock.withLock { _ = observers.removeValue(forKey: id) } }
}
