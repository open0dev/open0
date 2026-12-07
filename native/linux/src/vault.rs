// SPDX-License-Identifier: Apache-2.0
//! The Linux store's seal: ChaCha20-Poly1305 with a random key kept in its own 0600 file.
//!
//! Like an ssh host key, this keeps secrets from other users, not from root or this user: it
//! stops a copied or backed-up `host.json` from carrying device secrets and keys with it.
//! (The Secret Service, for desktops that have one, can come later.)

use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use open0_host::store::{create_private_dir, write_private, Vault};
use open0_proto::crypto::random_bytes;
use std::io;
use std::path::Path;

pub struct KeyFileVault {
    cipher: ChaCha20Poly1305,
}

impl KeyFileVault {
    /// Reads the key at `path`, or makes a new one there.
    pub fn open(path: &Path) -> io::Result<KeyFileVault> {
        let key = match std::fs::read(path) {
            Ok(k) if k.len() == 32 => k,
            Ok(_) => return Err(io::Error::other(format!("{} isn't a key: move it aside", path.display()))),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let k = random_bytes(32);
                if let Some(dir) = path.parent() {
                    create_private_dir(dir)?;
                }
                write_private(path, &k)?;
                k
            }
            Err(e) => return Err(e),
        };
        Ok(KeyFileVault { cipher: ChaCha20Poly1305::new(Key::from_slice(&key)) })
    }
}

impl Vault for KeyFileVault {
    fn seal(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        let nonce = random_bytes(12);
        let mut out = nonce.clone();
        out.extend(self.cipher.encrypt(Nonce::from_slice(&nonce), plain).map_err(|_| io::Error::other("seal"))?);
        Ok(out)
    }

    fn open(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
        if sealed.len() < 12 + 16 {
            return Err(io::Error::other("too short"));
        }
        let (nonce, body) = sealed.split_at(12);
        self.cipher.decrypt(Nonce::from_slice(nonce), body).map_err(|_| io::Error::other("wrong key or damaged"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use open0_host::store::Store;

    #[test]
    fn seals_with_a_private_key_file() {
        let dir = std::env::temp_dir().join(format!("open0-vault-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let key = dir.join("host.key");
        let vault = KeyFileVault::open(&key).unwrap();
        let sealed = vault.seal(b"device secrets").unwrap();
        assert!(!sealed.windows(6).any(|w| w == b"device"));
        assert_eq!(KeyFileVault::open(&key).unwrap().open(&sealed).unwrap(), b"device secrets");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&key).unwrap().permissions().mode() & 0o777, 0o600);
        }

        // Another key can't open it, so the store sets the file aside instead of using it.
        let path = dir.join("host.json");
        let mut store = Store::open(&path, Box::new(KeyFileVault::open(&key).unwrap()));
        store.state.settings.port = 7301;
        store.save().unwrap();
        assert_eq!(Store::open(&path, Box::new(KeyFileVault::open(&key).unwrap())).state.settings.port, 7301);
        let other = KeyFileVault::open(&dir.join("other.key")).unwrap();
        assert!(Store::open(&path, Box::new(other)).state.settings.port != 7301);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
