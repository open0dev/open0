// SPDX-License-Identifier: Apache-2.0
// Asks the person at this device to confirm it's them. Off until turned on.

import LocalAuthentication
import PortholeCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()

    @Published private(set) var policy: LockPolicy
    @Published private(set) var message: String?
    /// iPhone and iPad: the whole app is covered.
    @Published private(set) var locked: Bool
    /// Grows when everything must ask again, such as when the Mac's screen locks.
    @Published private(set) var generation = 0
    private(set) var asking = false
    private var lastInUse: TimeInterval?
    private var away = false

    private init() {
        let saved = Keychain.read("lock")
        var p = LockPolicy()
        if let known = saved.data.flatMap({ try? JSONDecoder().decode(LockPolicy.self, from: $0) }) {
            p = known
        } else if !saved.missing {
            p.on = true         // a lock that can't be read is still a lock
        }
        policy = p
        locked = p.on
    }

    /// "Face ID", "Touch ID", or the fallback when there is neither.
    static var methodName: String {
        let c = LAContext()
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch c.biometryType {
        case .faceID: return String(localized: "Face ID")
        case .touchID: return String(localized: "Touch ID")
        case .opticID: return String(localized: "Optic ID")
        default:
            #if os(iOS)
            return String(localized: "Passcode")
            #else
            return String(localized: "Password")
            #endif
        }
    }

    // MARK: Asking

    /// True if the lock is off, was opened recently enough, or the person confirms now.
    func require(_ reason: String) async -> Bool {
        guard policy.needsUnlock(since: lastInUse, now: LockPolicy.now()) else { return true }
        return await authenticate(reason)
    }

    /// Always asks, lock on or off: for answers that give access, such as allowing a Mac's request from this device.
    func confirmOwner(_ reason: String) async -> Bool {
        await authenticate(reason)
    }

    func allowConnection(to name: String) async -> Bool {
        if policy.on, policy.everyConnection { return await authenticate(String(localized: "connect to \(name)")) }
        #if os(iOS)
        return !locked              // opening the app already asked
        #else
        return await require(String(localized: "connect to \(name)"))
        #endif
    }

    /// No way past this: a device with no passcode can't confirm, so the answer is no.
    private func authenticate(_ reason: String) async -> Bool {
        guard !asking else { return false }
        asking = true
        defer { asking = false }
        #if os(macOS)
        // The Touch ID / password prompt deactivates the app; bring Porthole back afterwards so the
        // window that asked doesn't close (Settings) or drop behind and minimize (session window).
        defer { NSApp.activate() }
        #endif
        do {
            let started = generation
            #if os(iOS)
            let reason = reason.prefix(1).uppercased() + reason.dropFirst() + "."   // a sentence; macOS adds its own words
            #endif
            guard try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { return false }
            // The screen locked while asking: that confirmation no longer counts.
            guard started == generation else { return false }
            lastInUse = LockPolicy.now()
            locked = false
            message = nil
            return true
        } catch {
            switch (error as? LAError)?.code {
            case .userCancel, .appCancel, .systemCancel: message = nil
            case .passcodeNotSet: message = String(localized: "Set a passcode or password on this device first.")
            default: message = error.localizedDescription
            }
            return false
        }
    }

    /// For another prompt of ours: it also pushes the app back, and that isn't leaving.
    func whileAsking<T>(_ work: () async throws -> T) async rethrows -> T {
        let nested = asking
        asking = true
        defer { if !nested { asking = false } }
        return try await work()
    }

    // MARK: Following the app

    /// The app left the screen: the time to the next unlock starts here.
    func left() {
        // Our own prompt can push the app back; that isn't leaving.
        guard policy.on, !locked, !asking else { return }
        away = true
        lastInUse = LockPolicy.now()
    }

    func returned() {
        guard away else { return }
        away = false
        if policy.needsUnlock(since: lastInUse, now: LockPolicy.now()) { locked = true }
    }

    func unlockApp() async { _ = await authenticate("open Open0") }

    /// Forget the last unlock, whatever the time setting.
    func lockNow() {
        guard policy.on else { return }
        lastInUse = nil
        locked = true
        generation += 1
    }

    // MARK: Settings. Each change asks first, so nobody else can loosen the lock.

    func change(_ edit: @escaping (inout LockPolicy) -> Void) {
        Task {
            guard await authenticate(String(localized: "change Open0's lock")) else { return }
            var p = policy
            edit(&p)
            policy = p
            if !p.on { locked = false }
            if let d = try? JSONEncoder().encode(p) { Keychain.set(d, for: "lock") }
        }
    }
}

/// The same controls on every device.
struct LockSettings: View {
    @ObservedObject private var lock = AppLock.shared

    var body: some View {
        Toggle("Require \(AppLock.methodName)", isOn: Binding(get: { lock.policy.on }, set: { on in lock.change { $0.on = on } }))
        if lock.policy.on {
            Picker("Ask again", selection: Binding(get: { lock.policy.graceSeconds }, set: { s in lock.change { $0.graceSeconds = s } })) {
                ForEach(LockPolicy.choices, id: \.self) { Text(Self.label($0)).tag($0) }
            }
            Toggle("Also before every connection", isOn: Binding(get: { lock.policy.everyConnection },
                                                                 set: { on in lock.change { $0.everyConnection = on } }))
        }
        if let m = lock.message { Text(m).font(.footnote).foregroundStyle(.secondary) }
    }

    static func label(_ seconds: Int) -> String {
        switch seconds {
        case 0: return String(localized: "Every time")
        case ..<3600: return seconds == 60 ? String(localized: "After 1 minute") : String(localized: "After \(seconds / 60) minutes")
        default: return seconds == 3600 ? String(localized: "After 1 hour") : String(localized: "After \(seconds / 3600) hours")
        }
    }
}
