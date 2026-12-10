// SPDX-License-Identifier: Apache-2.0
//! `open0 install-service` and `open0 uninstall-service`: the systemd units in `linux/pkg`, with
//! the folder `open0d` is in filled in.

use std::path::{Path, PathBuf};
use std::process::Command;

const USER_UNIT: &str = include_str!("../pkg/open0.service");
const SYSTEM_UNIT: &str = include_str!("../pkg/open0@.service");

/// The unit text for `open0d` in `bin_dir`.
pub fn unit(system: bool, bin_dir: &Path) -> String {
    let template = if system { SYSTEM_UNIT } else { USER_UNIT };
    template.replace("@BINDIR@", &bin_dir.display().to_string())
}

fn bin_dir() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let dir = exe.parent().ok_or("open0 has no folder")?.to_path_buf();
    if !dir.join("open0d").exists() {
        return Err(format!("open0d isn't next to open0 in {}: install both there.", dir.display()));
    }
    Ok(dir)
}

fn user_unit_path() -> PathBuf {
    let config = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config"));
    config.join("systemd/user/open0.service")
}

const SYSTEM_PATH: &str = "/etc/systemd/system/open0@.service";

fn systemctl(args: &[&str]) -> bool {
    println!("$ systemctl {}", args.join(" "));
    match Command::new("systemctl").args(args).status() {
        Ok(s) => s.success(),
        Err(e) => {
            eprintln!("Couldn't run systemctl: {e}");
            false
        }
    }
}

pub fn install(args: &[String]) -> i32 {
    let (mut system, mut print) = (false, false);
    for a in args {
        match a.as_str() {
            "--system" => system = true,
            "--print" => print = true,
            other => {
                eprintln!("Unknown option {other:?}. Usage: open0 install-service [--system] [--print]");
                return 2;
            }
        }
    }
    let dir = match bin_dir() {
        Ok(d) => d,
        Err(e) if !print => {
            eprintln!("{e}");
            return 1;
        }
        Err(_) => PathBuf::from("/usr/local/bin"),
    };
    let text = unit(system, &dir);
    if print {
        print!("{text}");
        return 0;
    }
    let user = crate::current_user();
    if system {
        if unsafe { libc::geteuid() } != 0 {
            eprintln!(
                "The system service is installed by root: sudo {} install-service --system",
                dir.join("open0").display()
            );
            return 1;
        }
        if let Err(e) = std::fs::write(SYSTEM_PATH, text) {
            eprintln!("Couldn't write {SYSTEM_PATH}: {e}");
            return 1;
        }
        println!("Wrote {SYSTEM_PATH}.");
        systemctl(&["daemon-reload"]);
        println!("Start it for a user (never root) with:\n  systemctl enable --now open0@USER");
        return 0;
    }
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("Install the user service as the user who will use Open0, or use --system as root.");
        return 1;
    }
    let path = user_unit_path();
    if let Some(parent) = path.parent() {
        if let Err(e) = std::fs::create_dir_all(parent) {
            eprintln!("Couldn't make {}: {e}", parent.display());
            return 1;
        }
    }
    if let Err(e) = std::fs::write(&path, text) {
        eprintln!("Couldn't write {}: {e}", path.display());
        return 1;
    }
    println!("Wrote {}.", path.display());
    crate::screen::install_autostart();
    crate::screen::install_app_entry(&dir);
    if !(systemctl(&["--user", "daemon-reload"]) && systemctl(&["--user", "enable", "--now", "open0.service"])) {
        return 1;
    }
    let lingering = Command::new("loginctl")
        .args(["show-user", &user, "--property=Linger", "--value"])
        .output()
        .is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim() == "yes");
    // Lingering starts the user's services at boot, before anyone signs in, so the terminal is
    // there after a restart. Most systems let people turn it on for themselves.
    if !lingering {
        let on = Command::new("loginctl")
            .args(["enable-linger", &user])
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if on {
            println!("Open0 starts when this computer does, also before anyone signs in.");
        } else {
            println!(
                "To keep Open0 running when you're logged out, and start it at boot:\n  sudo loginctl enable-linger {user}"
            );
        }
    }
    println!("Next: `open0 pair` adds a device.");
    0
}

pub fn uninstall(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("Usage: open0 uninstall-service (the system service: systemctl disable --now open0@USER)");
        return 2;
    }
    systemctl(&["--user", "disable", "--now", "open0.service"]);
    crate::screen::remove_autostart();
    crate::screen::remove_app_entry();
    let path = user_unit_path();
    match std::fs::remove_file(&path) {
        Ok(()) => println!("Removed {}.", path.display()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => println!("No user service was installed."),
        Err(e) => {
            eprintln!("Couldn't remove {}: {e}", path.display());
            return 1;
        }
    }
    systemctl(&["--user", "daemon-reload"]);
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units_name_open0d_and_never_sandbox_sudo_away() {
        let u = unit(false, Path::new("/opt/open0"));
        assert!(u.contains("ExecStart=/opt/open0/open0d\n") && u.contains("WantedBy=default.target"));
        let s = unit(true, Path::new("/usr/local/bin"));
        assert!(s.contains("User=%i\n") && s.contains("ExecStart=/usr/local/bin/open0d\n"));
        for text in [&u, &s] {
            assert!(!text.contains("@BINDIR@"));
            // Only in the comment that says why not.
            assert!(!text.lines().any(|l| l.starts_with("NoNewPrivileges")));
        }
    }
}
