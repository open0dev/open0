// SPDX-License-Identifier: Apache-2.0
//! The lock screen of the signed-in desktop, through logind: whether it is locked (`LockedHint`,
//! which GNOME, KDE and others keep up to date), and unlocking it (`loginctl unlock-session`, which
//! the session's own user may do) once the account's password checks out. The password is checked
//! by `unix_chkpwd`, the helper PAM itself uses to check a user's own password without root, so
//! this works for local accounts; others (network accounts, fingerprint only) are refused.

use open0_proto::unlock::UnlockOutcome;
use std::io::Write;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const CHKPWD: [&str; 3] = ["/usr/sbin/unix_chkpwd", "/sbin/unix_chkpwd", "/usr/libexec/unix_chkpwd"];

fn loginctl(args: &[&str]) -> Option<String> {
    let out = Command::new("loginctl").args(args).stderr(Stdio::null()).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// The id of this user's graphical session, if one is signed in: the user's `Display` session, or
/// else their wayland or x11 session (some desktops don't set `Display`).
fn session() -> Option<String> {
    let uid = unsafe { libc::getuid() }.to_string();
    if let Some(s) = loginctl(&["show-user", &uid, "--property=Display", "--value"]).filter(|s| !s.is_empty()) {
        return Some(s);
    }
    let list = loginctl(&["list-sessions", "--no-legend"])?;
    list.lines()
        .filter_map(|l| {
            let mut cols = l.split_whitespace();
            let (id, owner) = (cols.next()?, cols.next()?);
            (owner == uid).then(|| id.to_string())
        })
        .find(|id| {
            loginctl(&["show-session", id, "--property=Type", "--value"]).is_some_and(|t| t == "wayland" || t == "x11")
        })
}

fn locked_hint(session: &str) -> Option<bool> {
    match loginctl(&["show-session", session, "--property=LockedHint", "--value"])?.as_str() {
        "yes" => Some(true),
        "no" => Some(false),
        _ => None,
    }
}

/// Whether the desktop is locked; None when there's no desktop or no logind to ask.
pub fn locked() -> Option<bool> {
    locked_hint(&session()?)
}

/// Whether `password` is this user's own, as the lock screen would check it.
fn password_ok(user: &str, password: &str) -> Option<bool> {
    let helper = CHKPWD.iter().find(|p| std::path::Path::new(p).exists())?;
    let mut child = Command::new(helper)
        .args([user, "nonull"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    {
        let mut stdin = child.stdin.take()?;
        let mut bytes = password.as_bytes().to_vec();
        bytes.push(0);
        let _ = stdin.write_all(&bytes);
        bytes.fill(0);
    }
    Some(child.wait().ok()?.success())
}

pub fn unlock(user: &str, password: &str) -> UnlockOutcome {
    let Some(session) = session() else { return UnlockOutcome::Refused };
    match locked_hint(&session) {
        Some(true) => {}
        Some(false) => return UnlockOutcome::NotLocked,
        None => return UnlockOutcome::Refused,
    }
    match password_ok(user, password) {
        Some(true) => {}
        Some(false) => {
            thread::sleep(Duration::from_secs(2)); // as slow as a wrong password at the computer
            return UnlockOutcome::WrongPassword;
        }
        None => return UnlockOutcome::Refused,
    }
    if loginctl(&["unlock-session", &session]).is_none() {
        return UnlockOutcome::Refused;
    }
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(5) {
        if locked_hint(&session) == Some(false) {
            return UnlockOutcome::Unlocked;
        }
        thread::sleep(Duration::from_millis(250));
    }
    UnlockOutcome::Refused
}
