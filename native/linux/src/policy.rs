// SPDX-License-Identifier: Apache-2.0
//! `/etc/open0/policy.json`: what an administrator allows on this computer. The service reads it
//! at start and whenever it changes, and can't write it. It only takes away:
//!
//! ```json
//! { "terminal": false, "getHelp": false, "autoRevokeDays": 7, "allowRoot": false }
//! ```
//!
//! - `terminal`: false ends every shell and refuses new ones.
//! - `getHelp`: false refuses `open0 help` and ends a help in progress.
//! - `autoRevokeDays`: devices unused this long are removed, whatever `open0 config` says.
//! - `allowRoot`: false makes `--allow-root` refuse to start.
//!
//! A file that can't be read or parsed turns the terminal and Get Help off (it fails closed), and
//! says why in the log. The policy binds the service, not the user running it: it is for the
//! computer's administrator, not a sandbox against that user.

use open0_host::Policy as EnginePolicy;
use serde::Deserialize;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

pub const PATH: &str = "/etc/open0/policy.json";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Policy {
    pub engine: EnginePolicy,
    pub allow_root: bool,
}

impl Default for Policy {
    fn default() -> Self {
        Policy { engine: EnginePolicy::default(), allow_root: true }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct File {
    terminal: Option<bool>,
    get_help: Option<bool>,
    auto_revoke_days: Option<u32>,
    allow_root: Option<bool>,
}

impl Policy {
    /// Everything off but Connect: for a policy file that is there but can't be used.
    pub fn closed() -> Self {
        Policy { engine: EnginePolicy { terminal: false, help: false, max_auto_revoke_days: None }, allow_root: false }
    }

    pub fn parse(text: &str) -> Result<Policy, String> {
        let f: File = serde_json::from_str(text).map_err(|e| e.to_string())?;
        Ok(Policy {
            engine: EnginePolicy {
                terminal: f.terminal.unwrap_or(true),
                help: f.get_help.unwrap_or(true),
                max_auto_revoke_days: f.auto_revoke_days.filter(|d| *d > 0),
            },
            allow_root: f.allow_root.unwrap_or(true),
        })
    }

    /// The policy at `path`: the default when there is no file, closed when it can't be used.
    pub fn load(path: &Path) -> (Policy, Option<String>) {
        match std::fs::read_to_string(path) {
            Ok(text) => match Policy::parse(&text) {
                Ok(p) => (p, None),
                Err(e) => (
                    Policy::closed(),
                    Some(format!("{}: {e}. Terminal and Get Help are off until it's fixed.", path.display())),
                ),
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (Policy::default(), None),
            Err(e) => (
                Policy::closed(),
                Some(format!("Couldn't read {}: {e}. Terminal and Get Help are off.", path.display())),
            ),
        }
    }

    /// What the policy turns off, in words, for `open0 status` and the log.
    pub fn describe(&self) -> Vec<String> {
        let mut out = Vec::new();
        if !self.engine.terminal {
            out.push("terminal off".to_string());
        }
        if !self.engine.help {
            out.push("Get Help off".to_string());
        }
        if let Some(d) = self.engine.max_auto_revoke_days {
            out.push(format!("devices removed after {d} days unused"));
        }
        if !self.allow_root {
            out.push("never as root".to_string());
        }
        out
    }
}

/// Re-reads the policy file when it appears, changes or goes.
pub struct Watch {
    path: PathBuf,
    seen: Option<(SystemTime, u64)>,
}

impl Watch {
    pub fn new(path: PathBuf) -> Watch {
        Watch { path, seen: None }
    }

    fn stamp(&self) -> Option<(SystemTime, u64)> {
        std::fs::metadata(&self.path).ok().map(|m| (m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len()))
    }

    /// The policy now, and any problem with its file.
    pub fn read(&mut self) -> (Policy, Option<String>) {
        self.seen = self.stamp();
        Policy::load(&self.path)
    }

    /// The new policy if the file changed since the last read.
    pub fn changed(&mut self) -> Option<(Policy, Option<String>)> {
        (self.stamp() != self.seen).then(|| self.read())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_and_fails_closed() {
        let p = Policy::parse(r#"{"terminal": false, "autoRevokeDays": 7}"#).unwrap();
        assert!(!p.engine.terminal && p.engine.help && p.allow_root);
        assert_eq!(p.engine.max_auto_revoke_days, Some(7));
        assert_eq!(p.describe(), vec!["terminal off", "devices removed after 7 days unused"]);
        assert_eq!(Policy::parse("{}").unwrap(), Policy::default());
        assert!(Policy::parse(r#"{"terminals": false}"#).is_err(), "a misspelt key isn't ignored");

        let dir = std::env::temp_dir().join(format!("open0-policy-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("policy.json");
        let _ = std::fs::remove_file(&path);
        assert_eq!(Policy::load(&path), (Policy::default(), None));
        std::fs::write(&path, "{not json").unwrap();
        let (p, problem) = Policy::load(&path);
        assert_eq!(p, Policy::closed());
        assert!(problem.unwrap().contains("Terminal and Get Help are off"));

        let mut w = Watch::new(path.clone());
        w.read();
        assert!(w.changed().is_none());
        std::fs::write(&path, r#"{"getHelp": false}"#).unwrap();
        let (p, _) = w.changed().expect("changed");
        assert!(!p.engine.help && p.engine.terminal);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(w.changed().map(|c| c.0), Some(Policy::default()));
    }
}
