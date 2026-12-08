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
    private var observers: [UUID: @Sendable () -> Void] = [:]

    public var windowIDs: Set<UInt32> { lock.withLock { ids } }

    /// Leaves this window (`NSWindow.windowNumber`) out of every capture, starting with the running one.
    public func exclude(_ windowID: UInt32) { change { $0.insert(windowID) } }
    public func include(_ windowID: UInt32) { change { $0.remove(windowID) } }

    private func change(_ body: (inout Set<UInt32>) -> Void) {
        let (changed, list): (Bool, [@Sendable () -> Void]) = lock.withLock {
            let before = ids
            body(&ids)
            return (before != ids, Array(observers.values))
        }
        if changed { list.forEach { $0() } }
    }

    /// Called after every change while the token lives.
    func observe(_ body: @escaping @Sendable () -> Void) -> Token {
        let t = Token()
        t.owner = self
        lock.withLock { observers[t.id] = body }
        return t
    }

    private func remove(_ id: UUID) { lock.withLock { _ = observers.removeValue(forKey: id) } }
}
