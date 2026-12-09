// SPDX-License-Identifier: Apache-2.0
// Who answers a call on the Mac (docs/VIDEO-CALL.md, "Auto-answer scope"). Auto-answer is a per-device switch, off by
// default, honored only when the calling device has Premium, never for a device Open0 can't identify, and never on an
// empty or locked Mac: so it can't become a way to watch a room.

import AVFoundation
import CoreGraphics
import Foundation

public enum CallPolicy {
    public enum Decision: Equatable, Sendable {
        /// Ask the person at the Mac.
        case ring
        /// Answer now, with the Mac's camera on or off.
        case answer(camera: Bool)
        /// Nobody can answer: decline with `unavailable`.
        case unavailable
    }

    /// How recently the keyboard or mouse must have been used at the Mac (not by the remote) to answer by itself.
    public static let presence: TimeInterval = 120

    public static func decide(switchOn: Bool, camera: Bool, peerPremium: Bool, identified: Bool,
                              locked: Bool, lastLocalInput: Date, now: Date = Date()) -> Decision {
        if locked { return .unavailable }
        guard switchOn, peerPremium, identified, now.timeIntervalSince(lastLocalInput) < presence else { return .ring }
        return .answer(camera: camera)
    }

    /// Whether the Mac may already use the microphone (and the camera, when it starts on) without asking.
    static func permissionsGranted(camera: Bool) -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && (!camera || AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
    }
}

/// Notices when the person at the Mac uses its keyboard or mouse. Input the remote injects doesn't count.
final class Presence: @unchecked Sendable {
    static let shared = Presence()
    private let last = LockedValue(Date.distantPast)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()

    var lastLocalInput: Date { last.withLock { $0 } }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now(), repeating: 1)
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    private func sample() {
        // Any keyboard, mouse or trackpad event, including those posted by the remote's injector.
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
        guard idle < 1.2 else { return }
        let injected = Date().timeIntervalSince(InputInjector.lastPost.withLock { $0 })
        guard injected > 1.5 else { return }        // the remote's own input; can't tell, so it doesn't count
        last.withLock { $0 = Date().addingTimeInterval(-idle) }
    }
}
