// SPDX-License-Identifier: Apache-2.0
// One Tailcat client per Mac for the whole app. Every client made with this device's key looks to the Mac like the
// same device, and a new one looks like that device restarting: the Mac resets the device's path, and connections
// on the older client stall for good. So a second client (a status check, the approvals listener) next to a session
// ended the session with "The connection was lost." Sharing one client lets a session, the status lights and the
// approvals listener each dial their own connection through it. Tests/PortholeCoreTests/TailcatSameKeyProbe.swift
// shows both behaviors.

import Foundation
import PortholeCore

enum TailcatClients {
    static let shared = ClientPool<TailcatClient>(make: { try TailcatClient(address: $0, identity: $1) },
                                                  close: { await $0.close() })
}

/// Shares one client per Mac address and device key, and closes it once nothing uses it.
actor ClientPool<Client: AnyObject & Sendable> {
    private struct Entry {
        let client: Client
        var users: Int
    }

    private let make: @Sendable (TailcatAddress, Identity) throws -> Client
    private let close: @Sendable (Client) async -> Void
    /// By Mac address and device key.
    private var entries: [String: Entry] = [:]

    init(make: @escaping @Sendable (TailcatAddress, Identity) throws -> Client, close: @escaping @Sendable (Client) async -> Void) {
        self.make = make
        self.close = close
    }

    /// The shared client for this Mac, made on first use. Each call needs one `release`.
    func acquire(_ address: TailcatAddress, identity: Identity) throws -> Client {
        let key = "\(address.rawValue)|\(identity.publicKey.rawValue)"
        if var e = entries[key] {
            e.users += 1
            entries[key] = e
            return e.client
        }
        let client = try make(address, identity)
        entries[key] = Entry(client: client, users: 1)
        return client
    }

    /// Closes the client once nothing uses it, so the next connection starts a fresh one. A client is never
    /// replaced while something still uses it, even after a failed connection: that would stall the rest.
    func release(_ client: Client) async {
        guard let (key, e) = entries.first(where: { $0.value.client === client }) else { return }
        if e.users > 1 { entries[key]?.users -= 1; return }
        entries[key] = nil
        await close(client)
    }
}
