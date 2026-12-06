// SPDX-License-Identifier: Apache-2.0
// Tailcat mixes a random 256-bit pre-shared key, carried in the Mac's address, into the WireGuard handshake. While
// the address stays secret, that keeps recorded sessions safe from a future quantum computer (SECURITY.md,
// "Post-quantum"). An all-zero key turns that layer off, so the Mac checks its own.

import Foundation

public enum PostQuantum {
    /// Whether a Tailcat identity carries a pre-shared key that isn't all zeros.
    public static func hasPresharedKey(_ identity: Identity) -> Bool {
        struct Keys: Decodable { var preshared_key: String? }
        guard let text = (try? JSONDecoder().decode(Keys.self, from: Data(identity.json.utf8)))?.preshared_key else { return false }
        let hex = text.hasPrefix("psk:") ? text.dropFirst(4) : Substring(text)
        return hex.count == 64 && hex.allSatisfy(\.isHexDigit) && hex.contains { $0 != "0" }
    }
}
