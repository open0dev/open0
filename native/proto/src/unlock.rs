// SPDX-License-Identifier: Apache-2.0
//! Unlocking a locked computer with a password saved on the device (docs/PROTOCOL.md: `lockState`,
//! `unlockKey`, `unlock`, `unlockResult`). The device keeps the password; the host keeps only a
//! key per device, and gets the password sealed with it once per session.

use crate::b64;
use aes_gcm::aead::{Aead, Payload};
use aes_gcm::{Aes256Gcm, KeyInit, Nonce};
use hkdf::Hkdf;
use serde::{Deserialize, Serialize};
use sha2::Sha256;

/// Host → client, at the start of a screen session and on change.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LockState {
    pub locked: bool,
    /// 32 random bytes, the same for the whole session.
    #[serde(with = "b64::data")]
    pub nonce: Vec<u8>,
}

/// Client → host: the key for a password being saved. The host answers `unlockReady`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnlockKey {
    pub id: String,
    #[serde(with = "b64::data")]
    pub key: Vec<u8>,
}

impl UnlockKey {
    /// A UUID and 32 bytes, as the apps make them.
    pub fn is_valid(&self) -> bool {
        self.key.len() == 32 && uuid::Uuid::parse_str(&self.id).is_ok()
    }
}

/// Host → client: the key with this id is stored.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnlockReady {
    pub id: String,
}

/// Client → host, at most once per session.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnlockRequest {
    pub id: String,
    #[serde(with = "b64::data")]
    pub sealed: Vec<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum UnlockOutcome {
    Unlocked,
    /// Checked, and the computer is still locked.
    WrongPassword,
    NotLocked,
    /// No such key here (removed on the computer).
    UnknownKey,
    CantType,
    Refused,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnlockResult {
    pub outcome: UnlockOutcome,
}

pub const MAX_PASSWORD: usize = 256;
const SIZE: usize = MAX_PASSWORD + 2;

/// Something that can be typed on one line.
pub fn is_usable(password: &str) -> bool {
    !password.is_empty()
        && password.len() <= MAX_PASSWORD
        && !password.chars().any(|c| c.is_control() || c == '\u{2028}' || c == '\u{2029}')
}

fn cipher(key: &[u8], nonce: &[u8]) -> Aes256Gcm {
    let mut k = [0u8; 32];
    Hkdf::<Sha256>::new(Some(nonce), key).expand(b"porthole-v1-unlock", &mut k).expect("32 bytes");
    Aes256Gcm::new(&k.into())
}

fn context(id: &str, host_id: &str) -> Vec<u8> {
    format!("{id}\n{host_id}").into_bytes()
}

/// AES-256-GCM, combined as CryptoKit does: 12-byte nonce, ciphertext, 16-byte tag. The same size
/// for every password.
pub fn seal(password: &str, key: &UnlockKey, nonce: &[u8], host_id: &str) -> Option<Vec<u8>> {
    if !is_usable(password) || !key.is_valid() || nonce.len() != 32 {
        return None;
    }
    let text = password.as_bytes();
    let mut plain = vec![(text.len() >> 8) as u8, (text.len() & 0xff) as u8];
    plain.extend_from_slice(text);
    plain.resize(SIZE, 0);
    let iv = crate::crypto::random_bytes(12);
    let aad = context(&key.id, host_id);
    let sealed = cipher(&key.key, nonce).encrypt(Nonce::from_slice(&iv), Payload { msg: &plain, aad: &aad }).ok()?;
    Some([iv, sealed].concat())
}

pub fn open(sealed: &[u8], key: &UnlockKey, nonce: &[u8], host_id: &str) -> Option<String> {
    if sealed.len() != SIZE + 28 || key.key.len() != 32 {
        return None;
    }
    let (iv, body) = sealed.split_at(12);
    let aad = context(&key.id, host_id);
    let plain = cipher(&key.key, nonce).decrypt(Nonce::from_slice(iv), Payload { msg: body, aad: &aad }).ok()?;
    let count = (usize::from(plain[0]) << 8) | usize::from(plain[1]);
    if count > MAX_PASSWORD {
        return None;
    }
    let s = String::from_utf8(plain[2..2 + count].to_vec()).ok()?;
    is_usable(&s).then_some(s)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> UnlockKey {
        UnlockKey { id: "6F9619FF-8B86-D011-B42D-00C04FC964FF".into(), key: vec![7; 32] }
    }

    #[test]
    fn sealed_opens_only_for_its_key_nonce_and_host() {
        let (k, nonce) = (key(), vec![1u8; 32]);
        let sealed = seal("correct horse ✓", &k, &nonce, "HOST").unwrap();
        assert_eq!(sealed.len(), 258 + 28);
        assert_eq!(seal("x", &k, &nonce, "HOST").unwrap().len(), sealed.len(), "every password the same size");
        assert_eq!(open(&sealed, &k, &nonce, "HOST").as_deref(), Some("correct horse ✓"));
        assert_eq!(open(&sealed, &k, &[2u8; 32], "HOST"), None);
        assert_eq!(open(&sealed, &k, &nonce, "OTHER"), None);
        assert_eq!(open(&sealed, &UnlockKey { key: vec![8; 32], ..k.clone() }, &nonce, "HOST"), None);
    }

    #[test]
    fn unusable_passwords() {
        assert!(!is_usable(""));
        assert!(!is_usable("a\nb"));
        assert!(!is_usable(&"a".repeat(257)));
        assert!(is_usable("pässwörd"));
        assert!(!UnlockKey { id: "x".into(), key: vec![0; 32] }.is_valid());
    }

    #[test]
    fn messages_as_the_apps_write_them() {
        let r: UnlockResult = serde_json::from_str(r#"{"outcome":"wrongPassword"}"#).unwrap();
        assert_eq!(r.outcome, UnlockOutcome::WrongPassword);
        let k: UnlockKey = serde_json::from_str(r#"{"id":"A","key":"AAAA"}"#).unwrap();
        assert_eq!(k.key, vec![0, 0, 0]);
    }
}
