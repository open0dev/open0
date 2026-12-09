// SPDX-License-Identifier: Apache-2.0
//! The CLI side of screen sharing: `open0 get-openh264`, and the autostart entry that tells the
//! service where the desktop is.

use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};

/// Desktops that start through systemd pass `DISPLAY` and the rest to the user manager at sign-in;
/// others don't. This runs at every sign-in to a desktop and does it, so `open0d` (started at boot)
/// finds the desktop.
pub const AUTOSTART: &str = "\
[Desktop Entry]
Type=Application
Name=Open0 desktop
Comment=Lets Open0 share this desktop with your devices
Exec=dbus-update-activation-environment --systemd DISPLAY XAUTHORITY WAYLAND_DISPLAY XDG_SESSION_TYPE XDG_CURRENT_DESKTOP
NoDisplay=true
X-GNOME-Autostart-Phase=Initialization
";

pub fn autostart_path() -> Option<PathBuf> {
    let config = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?;
    Some(config.join("autostart/open0-desktop.desktop"))
}

/// Writes the autostart entry, and passes this session's variables on now when run from a desktop.
pub fn install_autostart() {
    let Some(path) = autostart_path() else { return };
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    match std::fs::write(&path, AUTOSTART) {
        Ok(()) => println!("Wrote {} (tells Open0 where your desktop is at sign-in).", path.display()),
        Err(e) => eprintln!("Couldn't write {}: {e}", path.display()),
    }
    if std::env::var_os("DISPLAY").is_some() || std::env::var_os("WAYLAND_DISPLAY").is_some() {
        let _ = Command::new("dbus-update-activation-environment")
            .args(["--systemd", "DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP"])
            .stderr(Stdio::null())
            .status();
    }
}

pub fn remove_autostart() {
    if let Some(path) = autostart_path() {
        let _ = std::fs::remove_file(path);
    }
}

fn sha256_hex(data: &[u8]) -> String {
    use sha2::Digest;
    sha2::Sha256::digest(data).iter().map(|b| format!("{b:02x}")).collect()
}

/// `open0 get-openh264`: downloads Cisco's OpenH264 build (the H.264 encoder the screen needs)
/// from Cisco, checks it against Cisco's SHA-256, and keeps it in ~/.local/share/open0.
pub fn get_openh264(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("Usage: open0 get-openh264");
        return 2;
    }
    #[cfg(target_os = "linux")]
    {
        use crate::desktop::encoder;
        let (Some((file, sha)), Some(dir)) = (encoder::cisco_file(), encoder::download_dir()) else {
            eprintln!("Cisco has no OpenH264 build for this computer ({}).", std::env::consts::ARCH);
            return 1;
        };
        if encoder::load().is_ok() {
            println!("OpenH264 is already installed.");
            return 0;
        }
        let url = format!("http://ciscobinary.openh264.org/{file}.bz2");
        println!("OpenH264 Video Codec provided by Cisco Systems, Inc.\nDownloading {url}…");
        let downloaded = Command::new("sh")
            .args(["-c", "curl -fsSL \"$1\" | bunzip2", "sh", &url])
            .stderr(Stdio::inherit())
            .output();
        let data = match downloaded {
            Ok(o) if o.status.success() && !o.stdout.is_empty() => o.stdout,
            Ok(_) => {
                eprintln!("The download failed. It needs curl and bunzip2.");
                return 1;
            }
            Err(e) => {
                eprintln!("Couldn't run curl: {e}");
                return 1;
            }
        };
        let got = sha256_hex(&data);
        if got != sha {
            eprintln!("The file doesn't match Cisco's SHA-256 ({got}), so it wasn't kept.");
            return 1;
        }
        let path = dir.join(file);
        let written = std::fs::create_dir_all(&dir).and_then(|()| {
            let mut f = std::fs::File::create(&path)?;
            f.write_all(&data)
        });
        if let Err(e) = written {
            eprintln!("Couldn't write {}: {e}", path.display());
            return 1;
        }
        match encoder::load() {
            Ok(_) => {
                println!("Installed {}. Screen sharing can encode video now.", path.display());
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = sha256_hex;
        eprintln!("Screen sharing is only on Linux.");
        1
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn hash() {
        assert_eq!(super::sha256_hex(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }
}
