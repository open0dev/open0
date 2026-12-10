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

/// The app id desktops know Open0 by (`dev.open0.Open0`): the screen sharing portal asks for an
/// installed desktop entry with that name before it lets the helper register under it.
pub const APP_ID: &str = "dev.open0.Open0";

fn app_entry_path() -> Option<PathBuf> {
    let data = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share")))?;
    Some(data.join(format!("applications/{APP_ID}.desktop")))
}

/// Writes the hidden desktop entry for `open0` in `bin_dir`.
pub fn install_app_entry(bin_dir: &std::path::Path) {
    let Some(path) = app_entry_path() else { return };
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let text = format!(
        "[Desktop Entry]\nType=Application\nName=Open0\nComment=Share this computer's screen and terminal with your Open0 devices\nExec={} status\nTerminal=true\nNoDisplay=true\n",
        bin_dir.join("open0").display()
    );
    if let Err(e) = std::fs::write(&path, text) {
        eprintln!("Couldn't write {}: {e}", path.display());
    }
}

pub fn remove_app_entry() {
    if let Some(path) = app_entry_path() {
        let _ = std::fs::remove_file(path);
    }
}

pub fn remove_autostart() {
    if let Some(path) = autostart_path() {
        let _ = std::fs::remove_file(path);
    }
}

/// `open0 allow-screen`: on a Wayland desktop, asks now (while you're at the computer) to allow
/// screen sharing, so devices can open the screen later without anyone there. The answer is kept
/// as the portal's restore token.
pub fn allow_screen(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("Usage: open0 allow-screen");
        return 2;
    }
    #[cfg(target_os = "linux")]
    {
        use crate::desktop::{helper, wayland, SessionEnv};
        let env = SessionEnv::find();
        if !env.wayland {
            println!("{}: nothing to allow, the screen is shared as it is.", crate::desktop::describe(&env));
            return 0;
        }
        let Some(path) = wayland::helper_path() else {
            eprintln!("open0-wayland isn't installed next to open0.");
            return 1;
        };
        println!("Your desktop will ask to share the screen and allow remote control. Choose your screen,");
        println!("turn on \"Remember this selection\" (or similar) if it's offered, and click Share.");
        let mut cmd = Command::new(path);
        cmd.stdin(Stdio::piped()).stdout(Stdio::piped());
        for (k, v) in &env.vars {
            cmd.env(k, v);
        }
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                eprintln!("Couldn't start open0-wayland: {e}");
                return 1;
            }
        };
        let mut out = child.stdout.take().expect("piped");
        let mut code = 1;
        while let Ok(Some((kind, payload))) = helper::read_frame(&mut out) {
            match kind {
                helper::HELPER_READY => {
                    println!("Allowed. Your devices can open this screen now, also when nobody is at the computer.");
                    code = 0;
                    break;
                }
                helper::HELPER_FAILED => {
                    eprintln!("Not allowed: {}", String::from_utf8_lossy(&payload));
                    break;
                }
                helper::HELPER_LOG => println!("{}", String::from_utf8_lossy(&payload)),
                _ => {}
            }
        }
        let _ = child.kill();
        let _ = child.wait();
        code
    }
    #[cfg(not(target_os = "linux"))]
    {
        eprintln!("Screen sharing is only on Linux.");
        1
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
        let downloaded = Command::new("curl").args(["-fsSL", "--retry", "2", &url]).stderr(Stdio::inherit()).output();
        let packed = match downloaded {
            Ok(o) if o.status.success() && !o.stdout.is_empty() => o.stdout,
            Ok(_) => {
                eprintln!("The download failed.");
                return 1;
            }
            Err(e) => {
                eprintln!("Couldn't run curl: {e}");
                return 1;
            }
        };
        let mut data = Vec::new();
        if let Err(e) = std::io::Read::read_to_end(&mut bzip2::read::BzDecoder::new(&packed[..]), &mut data) {
            eprintln!("The download didn't unpack: {e}");
            return 1;
        }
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
