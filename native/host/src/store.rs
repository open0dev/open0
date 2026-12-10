// SPDX-License-Identifier: Apache-2.0
//! What the helper keeps between runs: its ID and signing key, the trusted Tailcat identity,
//! trusted devices and settings. The whole file is sealed by a `Vault` (DPAPI on Windows, a
//! key file on Linux), the counterpart of the Mac's keychain item. On Unix it is 0600.

use open0_proto::{b64, DeviceInfo};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::Keys;

pub fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Seals the stored state for this user on this PC.
pub trait Vault: Send + Sync {
    fn seal(&self, plain: &[u8]) -> std::io::Result<Vec<u8>>;
    fn open(&self, sealed: &[u8]) -> std::io::Result<Vec<u8>>;
}

/// No protection. Tests only.
pub struct PlainVault;

impl Vault for PlainVault {
    fn seal(&self, plain: &[u8]) -> std::io::Result<Vec<u8>> {
        Ok(plain.to_vec())
    }
    fn open(&self, sealed: &[u8]) -> std::io::Result<Vec<u8>> {
        Ok(sealed.to_vec())
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    /// Trusted devices unused this long are removed. 0 = never.
    pub auto_revoke_days: u32,
    /// Command on a Mac keyboard types Ctrl.
    pub command_as_control: bool,
    pub port: u16,
    /// Asked on first start. `None` until answered.
    pub open_at_sign_in: Option<bool>,
    /// The name devices see. `None`: the computer's name.
    pub host_name: Option<String>,
    /// Install updates on their own.
    pub auto_update: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            auto_revoke_days: 30,
            command_as_control: true,
            port: open0_proto::DEFAULT_PORT,
            open_at_sign_in: None,
            host_name: None,
            auto_update: true,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TrustedDevice {
    pub id: String,
    pub name: String,
    #[serde(with = "b64::data")]
    pub secret: Vec<u8>,
    pub tailcat_public_key: String,
    pub paired_at: u64,
    pub last_used: u64,
    #[serde(default)]
    pub info: Option<DeviceInfo>,
    /// Whether this device may open a terminal. On unless switched off; older files have no field.
    #[serde(default = "on")]
    pub terminal: bool,
}

fn on() -> bool {
    true
}

impl TrustedDevice {
    pub fn expired(&self, days: u32, now: u64) -> bool {
        days > 0 && now.saturating_sub(self.last_used) > u64::from(days) * 86_400
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct State {
    pub host_id: String,
    #[serde(with = "b64::data")]
    pub signing_key: Vec<u8>,
    /// The long-lived Tailcat identity trusted devices connect to.
    pub trusted_keys: Option<Keys>,
    /// Pinned relay region, so the trusted address never changes.
    pub region_id: Option<i64>,
    pub devices: Vec<TrustedDevice>,
    pub settings: Settings,
    /// Keys from devices that saved this computer's password, to unlock it (never the password).
    #[serde(default)]
    pub unlock_keys: Vec<StoredUnlockKey>,
}

/// A key shared with a device that saved this computer's password.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct StoredUnlockKey {
    pub id: String,
    #[serde(with = "b64::data")]
    pub key: Vec<u8>,
    pub name: String,
    /// Removed with its device.
    pub device_id: String,
    pub added_at: u64,
}

impl StoredUnlockKey {
    const LIMIT: usize = 50;

    /// The list with `k` added, or None if not accepted: a known id never gets another key.
    pub fn adding(
        k: &open0_proto::unlock::UnlockKey,
        name: &str,
        device_id: &str,
        list: &[StoredUnlockKey],
        now: u64,
    ) -> Option<Vec<StoredUnlockKey>> {
        if !k.is_valid() {
            return None;
        }
        if let Some(old) = list.iter().find(|o| o.id == k.id) {
            let same = open0_proto::crypto::constant_time_eq(&old.key, &k.key) && old.device_id == device_id;
            return same.then(|| list.to_vec());
        }
        let mut out = list.to_vec();
        out.push(StoredUnlockKey {
            id: k.id.clone(),
            key: k.key.clone(),
            name: name.chars().take(80).collect(),
            device_id: device_id.into(),
            added_at: now,
        });
        let extra = out.len().saturating_sub(Self::LIMIT);
        out.drain(..extra);
        Some(out)
    }
}

impl State {
    pub fn new() -> Self {
        Self {
            host_id: uuid::Uuid::new_v4().to_string().to_uppercase(),
            signing_key: open0_proto::crypto::host_proof::new_key().to_vec(),
            trusted_keys: None,
            region_id: None,
            devices: Vec::new(),
            settings: Settings::default(),
            unlock_keys: Vec::new(),
        }
    }

    pub fn signing_key(&self) -> [u8; 32] {
        self.signing_key.as_slice().try_into().unwrap_or([0; 32])
    }
}

impl Default for State {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Serialize, Deserialize)]
struct File {
    v: u32,
    #[serde(with = "b64::data")]
    sealed: Vec<u8>,
}

pub struct Store {
    path: Option<PathBuf>,
    vault: Box<dyn Vault>,
    pub state: State,
}

impl Store {
    /// In memory only.
    pub fn memory() -> Self {
        Self { path: None, vault: Box::new(PlainVault), state: State::new() }
    }

    /// Reads `path`, or starts fresh if it's missing. A file that can't be opened (another
    /// user's, or damaged) is set aside rather than overwritten.
    pub fn open(path: &Path, vault: Box<dyn Vault>) -> Self {
        let state = std::fs::read(path).ok().and_then(|bytes| {
            let parsed = serde_json::from_slice::<File>(&bytes)
                .ok()
                .and_then(|f| vault.open(&f.sealed).ok())
                .and_then(|plain| serde_json::from_slice::<State>(&plain).ok());
            if parsed.is_none() {
                let _ = std::fs::rename(path, path.with_extension("unreadable"));
            }
            parsed
        });
        let mut store = Self { path: Some(path.to_path_buf()), vault, state: state.unwrap_or_default() };
        if store.state.signing_key.len() != 32 {
            store.state.signing_key = open0_proto::crypto::host_proof::new_key().to_vec();
        }
        store
    }

    pub fn save(&self) -> std::io::Result<()> {
        let Some(path) = &self.path else { return Ok(()) };
        let plain = serde_json::to_vec(&self.state).expect("JSON");
        let file = File { v: 1, sealed: self.vault.seal(&plain)? };
        if let Some(dir) = path.parent() {
            create_private_dir(dir)?;
        }
        let tmp = path.with_extension("tmp");
        write_private(&tmp, &serde_json::to_vec(&file).expect("JSON"))?;
        std::fs::rename(tmp, path)
    }
}

/// A directory only this user can open (0700 on Unix), with its parents.
pub fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)
    }
    #[cfg(not(unix))]
    std::fs::create_dir_all(dir)
}

/// Writes a file only this user can read (0600 on Unix, from the start: never readable by others).
pub fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let _ = std::fs::remove_file(path);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut f = options.open(path)?;
    f.write_all(bytes)?;
    f.sync_all()
}

#[cfg(test)]
mod tests {
    use super::*;

    struct XorVault;
    impl Vault for XorVault {
        fn seal(&self, p: &[u8]) -> std::io::Result<Vec<u8>> {
            Ok(p.iter().map(|b| b ^ 0x5a).collect())
        }
        fn open(&self, s: &[u8]) -> std::io::Result<Vec<u8>> {
            self.seal(s)
        }
    }

    fn temp_path(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("open0-store-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir.join("host.json")
    }

    #[test]
    fn saves_sealed_and_reads_back() {
        let path = temp_path("rt");
        let mut s = Store::open(&path, Box::new(XorVault));
        s.state.devices.push(TrustedDevice {
            id: "D".into(),
            name: "Ann's iPhone".into(),
            secret: vec![7; 32],
            tailcat_public_key: "nodekey:aa".into(),
            paired_at: 1,
            last_used: 2,
            info: None,
            terminal: false,
        });
        s.state.settings.open_at_sign_in = Some(true);
        s.save().unwrap();
        let raw = std::fs::read_to_string(&path).unwrap();
        assert!(!raw.contains("Ann") && !raw.contains("nodekey"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
            assert_eq!(std::fs::metadata(path.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
        }
        let again = Store::open(&path, Box::new(XorVault));
        assert_eq!(again.state, s.state);
    }

    #[test]
    fn sets_aside_a_file_it_cannot_open() {
        let path = temp_path("bad");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"{\"v\":1,\"sealed\":\"AAAA\"}").unwrap();
        let s = Store::open(&path, Box::new(XorVault));
        assert!(s.state.devices.is_empty());
        assert!(path.with_extension("unreadable").exists());
    }

    #[test]
    fn expiry() {
        let d = TrustedDevice {
            id: "D".into(),
            name: "x".into(),
            secret: vec![],
            tailcat_public_key: String::new(),
            paired_at: 0,
            last_used: 1_000,
            info: None,
            terminal: true,
        };
        assert!(!d.expired(30, 1_000 + 30 * 86_400));
        assert!(d.expired(30, 1_001 + 30 * 86_400));
        assert!(!d.expired(0, u64::MAX));
    }
}
