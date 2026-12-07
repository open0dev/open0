// SPDX-License-Identifier: Apache-2.0
// The stable name an install of the app goes by, without giving away its key.

import CryptoKit
import Foundation

public enum InstallID {
    /// 32 hex characters of SHA-256 over "porthole-v1-install" ‖ the device's public key (as text).
    public static func from(publicKey: String) -> String {
        var h = SHA256()
        h.update(data: Data("porthole-v1-install".utf8))
        h.update(data: Data(publicKey.utf8))
        return h.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// What a Mac accepts from a hello: exactly 32 lowercase hex characters.
    public static func isValid(_ s: String?) -> Bool {
        guard let s, s.count == 32 else { return false }
        return s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}
