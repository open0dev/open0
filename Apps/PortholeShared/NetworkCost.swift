// SPDX-License-Identifier: Apache-2.0
// Whether this device is on cellular data or a hotspot, for the quality a session starts with.

import Foundation
import Network

enum NetworkCost {
    private static let monitor = NWPathMonitor()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var isExpensive = false

    /// Starts watching. Sessions take a moment to connect, so the answer is known by then.
    static func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { path in
            lock.lock(); isExpensive = path.isExpensive; lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "open0.network-cost"))
    }

    /// Cellular data, or a personal hotspot.
    static var expensive: Bool {
        lock.lock(); defer { lock.unlock() }
        return isExpensive
    }
}
