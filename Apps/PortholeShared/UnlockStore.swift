// SPDX-License-Identifier: Apache-2.0
// The password of a Mac, saved on this device only. Reading it always needs Face ID, Touch ID or Optic ID,
// and adding or removing a face or finger makes it unreadable.

import Foundation
import LocalAuthentication
import PortholeCore
import Security
#if os(macOS)
import AppKit
#endif

enum UnlockStore {
    private struct Saved: Codable { var key: UnlockKey; var password: String }
    enum Problem: Error { case cancelled, gone, failed }

    private static let service = "app.porthole.unlock"
    private static let listKey = "unlock.macs"          // [host ID: paused]. No secret.

    /// Needs biometrics, and on a Mac a build signed for the protected Keychain.
    static var available: Bool {
        #if os(macOS)
        guard SyncStore.shared != nil else { return false }
        #endif
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    static func isSaved(_ hostID: String) -> Bool { list[hostID] != nil }
    /// The saved password didn't work, so it isn't tried again by itself.
    static func isPaused(_ hostID: String) -> Bool { list[hostID] == true }
    static func pause(_ hostID: String) { if list[hostID] != nil { list[hostID] = true } }

    private static var list: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: listKey) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: listKey) }
    }

    private static func query(_ hostID: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: hostID,
         kSecAttrSynchronizable: false, kSecUseDataProtectionKeychain: true]
    }

    private static func pendingAccount(_ hostID: String) -> String { "unlock.pending.\(hostID)" }

    /// The key still has to reach the Mac, at the next connection.
    static func pendingKey(_ hostID: String) -> UnlockKey? {
        Keychain.get(pendingAccount(hostID)).flatMap { try? JSONDecoder().decode(UnlockKey.self, from: $0) }
    }
    static func keyDelivered(_ hostID: String, id: String) {
        if pendingKey(hostID)?.id == id { Keychain.delete(pendingAccount(hostID)) }
    }

    static func save(_ password: String, for hostID: String) throws {
        guard UnlockSeal.isUsable(password) else { throw WireError.unexpected(String(localized: "Enter the computer's password, up to \(UnlockSeal.maxPassword) bytes.")) }
        guard available, let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .biometryCurrentSet, nil) else {
            throw WireError.unexpected(String(localized: "Set up Face ID or Touch ID on this device first."))
        }
        remove(hostID)
        let saved = Saved(key: UnlockKey(), password: password)
        let item = query(hostID).merging([kSecValueData: try JSONEncoder().encode(saved), kSecAttrAccessControl: access]) { $1 }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw WireError.unexpected(String(localized: "Couldn't save the password on this device.")) }
        Keychain.set(try JSONEncoder().encode(saved.key), for: pendingAccount(hostID))
        list[hostID] = false
    }

    static func remove(_ hostID: String) {
        SecItemDelete(query(hostID) as CFDictionary)
        Keychain.delete(pendingAccount(hostID))
        list[hostID] = nil
    }

    /// Asks for Face ID or Touch ID, then seals the password for this Mac and session. The password goes nowhere else.
    static func sealed(for hostID: String, name: String, nonce: Data) async throws -> UnlockRequest {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        #if os(macOS)
        // The Touch ID prompt deactivates the app; bring the session window back so it doesn't minimize.
        defer { NSApp.activate() }
        #endif
        #if os(iOS)
        let reason = String(localized: "Log in to \(name).")
        #else
        let reason = String(localized: "log in to \(name)")
        #endif
        // Asked here, then checked by the Keychain itself with the same answer, so there is one prompt.
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) else { throw Problem.cancelled }
        } catch {
            switch (error as? LAError)?.code {
            case .biometryNotEnrolled, .passcodeNotSet: throw Problem.gone
            case .biometryLockout, .biometryNotAvailable: throw Problem.failed
            default: throw Problem.cancelled
            }
        }
        let q = query(hostID).merging([kSecReturnData: true, kSecUseAuthenticationContext: context]) { $1 }
        return try await Task.detached {
            var out: CFTypeRef?
            switch SecItemCopyMatching(q as CFDictionary, &out) {
            case errSecSuccess: break
            case errSecUserCanceled: throw Problem.cancelled
            case errSecItemNotFound: throw Problem.gone
            default: throw Problem.failed
            }
            guard let data = out as? Data, let saved = try? JSONDecoder().decode(Saved.self, from: data) else { throw Problem.gone }
            return UnlockRequest(id: saved.key.id, sealed: try UnlockSeal.seal(saved.password, key: saved.key, nonce: nonce, hostID: hostID))
        }.value
    }
}
