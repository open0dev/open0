// SPDX-License-Identifier: Apache-2.0
//! The pairing code, session HMAC and `HostProof`, as in `Pairing.swift`.

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use hmac::{Hmac, Mac};
use rand::RngCore;
use sha2::{Digest, Sha256};

type HmacSha256 = Hmac<Sha256>;

pub fn random_bytes(n: usize) -> Vec<u8> {
    let mut v = vec![0u8; n];
    rand::rngs::OsRng.fill_bytes(&mut v);
    v
}

/// The 4 digits both sides show while pairing: the first 4 bytes of
/// SHA-256("porthole-v1-pairing-code" ‖ token ‖ device key) as a big-endian number, mod 10000.
pub fn pairing_code(token: &[u8], device_key: &str) -> String {
    let mut h = Sha256::new();
    h.update(b"porthole-v1-pairing-code");
    h.update(token);
    h.update(device_key.as_bytes());
    let d = h.finalize();
    let n = u32::from_be_bytes([d[0], d[1], d[2], d[3]]);
    format!("{:04}", n % 10_000)
}

/// Session auth over Tailcat: HMAC-SHA256(deviceSecret, nonce ‖ "porthole-v1-session").
pub mod session {
    use super::*;

    const CONTEXT: &[u8] = b"porthole-v1-session";

    pub fn mac(secret: &[u8], nonce: &[u8]) -> Vec<u8> {
        let mut m = HmacSha256::new_from_slice(secret).expect("HMAC takes any key length");
        m.update(nonce);
        m.update(CONTEXT);
        m.finalize().into_bytes().to_vec()
    }

    /// Constant-time.
    pub fn verify(mac: &[u8], secret: &[u8], nonce: &[u8]) -> bool {
        let mut m = HmacSha256::new_from_slice(secret).expect("HMAC takes any key length");
        m.update(nonce);
        m.update(CONTEXT);
        m.verify_slice(mac).is_ok()
    }
}

/// Constant-time comparison for pairing tokens.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}

/// Proves which host answered: Ed25519 over "porthole-v1-host" ‖ hostNonce ‖ UTF-8 hostID.
/// The private key is the 32-byte seed, as CryptoKit's `rawRepresentation`.
pub mod host_proof {
    use super::*;

    const CONTEXT: &[u8] = b"porthole-v1-host";
    pub const NONCE_LEN: usize = 32;

    fn message(nonce: &[u8], host_id: &str) -> Vec<u8> {
        [CONTEXT, nonce, host_id.as_bytes()].concat()
    }

    pub fn new_key() -> [u8; 32] {
        SigningKey::generate(&mut rand::rngs::OsRng).to_bytes()
    }

    pub fn public_key(private_key: &[u8; 32]) -> [u8; 32] {
        SigningKey::from_bytes(private_key).verifying_key().to_bytes()
    }

    /// `None` unless the nonce is 32 bytes, as on the Mac.
    pub fn sign(private_key: &[u8; 32], nonce: &[u8], host_id: &str) -> Option<Vec<u8>> {
        (nonce.len() == NONCE_LEN)
            .then(|| SigningKey::from_bytes(private_key).sign(&message(nonce, host_id)).to_bytes().to_vec())
    }

    pub fn verify(public_key: &[u8], signature: &[u8], nonce: &[u8], host_id: &str) -> bool {
        let (Ok(pk), Ok(sig)) = (<[u8; 32]>::try_from(public_key), <[u8; 64]>::try_from(signature)) else {
            return false;
        };
        let Ok(key) = VerifyingKey::from_bytes(&pk) else { return false };
        key.verify(&message(nonce, host_id), &Signature::from_bytes(&sig)).is_ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(b: &[u8]) -> String {
        b.iter().map(|x| format!("{x:02x}")).collect()
    }

    // Expected values below come from the Swift code (CryptoKit) with the same inputs.

    #[test]
    fn pairing_code_matches_swift() {
        let token: Vec<u8> = (0..24).collect();
        assert_eq!(pairing_code(&token, "nodekey:0123456789abcdef"), "7560");
    }

    #[test]
    fn session_mac_matches_swift() {
        let secret = [7u8; 32];
        let nonce: Vec<u8> = (0..32).map(|i| 255 - i as u8).collect();
        let mac = session::mac(&secret, &nonce);
        assert_eq!(hex(&mac), "393074fd6a3d694827f2923b5d66791eb9a980b072a57ac60f61a8c487419b09");
        assert!(session::verify(&mac, &secret, &nonce));
        assert!(!session::verify(&mac, &[8u8; 32], &nonce));
        assert!(!session::verify(&mac[..31], &secret, &nonce));
    }

    #[test]
    fn host_key_matches_cryptokit() {
        assert_eq!(
            hex(&host_proof::public_key(&[9u8; 32])),
            "fd1724385aa0c75b64fb78cd602fa1d991fdebf76b13c58ed702eac835e9f618"
        );
    }

    #[test]
    fn host_proof_signs_and_verifies() {
        let key = host_proof::new_key();
        let public = host_proof::public_key(&key);
        let nonce = random_bytes(32);
        let sig = host_proof::sign(&key, &nonce, "HOST").unwrap();
        assert!(host_proof::verify(&public, &sig, &nonce, "HOST"));
        assert!(!host_proof::verify(&public, &sig, &nonce, "OTHER"));
        assert!(host_proof::sign(&key, &nonce[..16], "HOST").is_none());
        assert!(!host_proof::verify(&public[..31], &sig, &nonce, "HOST"));
    }

    #[test]
    fn constant_time_eq_works() {
        assert!(constant_time_eq(b"abc", b"abc"));
        assert!(!constant_time_eq(b"abc", b"abd"));
        assert!(!constant_time_eq(b"abc", b"ab"));
    }
}
