// SPDX-License-Identifier: Apache-2.0
//! `open0`: the Open0 for Linux CLI. Most commands talk to the running service (`open0d`).

#[cfg(not(unix))]
fn main() {
    eprintln!("open0 (Open0 for Linux) only runs on Linux.");
    std::process::exit(1);
}

#[cfg(unix)]
const USAGE: &str = "\
open0 VERSION: Open0 for Linux. A terminal and this computer's screen for the Open0 apps.

  open0 pair [--no-terminal]      add a device (QR code and link); it may open a shell as you
  open0 help                      Get Help: a one-time shell for someone helping you, until Ctrl-C
  open0 end-help                  end the help in progress
  open0 devices [--ids]           list the devices you've added
  open0 remove DEVICE             remove a device; its shell ends
  open0 terminal DEVICE on|off    let a device open a terminal, or not
  open0 status                    what's running, who's connected, the policy
  open0 config [auto-revoke DAYS] [name NAME]
                                  remove devices unused for DAYS (0: never); the name devices see
  open0 install-service [--system] [--print]
                                  run open0d with systemd (as you; --system: for a user, as root)
  open0 uninstall-service
  open0 serve [--pair]            run the service in the foreground (pairs a device the first time)
  open0 get-openh264              download Cisco's H.264 encoder, which screen sharing needs
  open0 allow-screen              Wayland: allow screen sharing now, so it works when you're away
  open0 info                      what this computer tells a device
  open0 version

The service: open0d [--config DIR] [--tailcat-lib PATH] [--allow-root] [--no-screen]. Its log (one line per
device added or removed, session, help and policy change) is the systemd journal:
journalctl --user -u open0. An administrator can limit it in /etc/open0/policy.json.
Screen sharing: X11 desktops as they are; Wayland desktops (GNOME, KDE) once allowed at the computer.
";

#[cfg(unix)]
fn main() {
    use open0_linux::{cli, daemon, system, units};
    let args: Vec<String> = std::env::args().skip(1).collect();
    let rest = args.get(1..).unwrap_or_default();
    let code = match args.first().map(String::as_str) {
        Some("serve") => daemon::run(rest, true),
        Some("pair") => cli::pair(rest, false),
        Some("help") => cli::pair(rest, true),
        Some("end-help") => cli::end_help(),
        Some("devices") => cli::devices(rest),
        Some("remove") => cli::remove(rest),
        Some("terminal") if rest.len() == 2 => cli::terminal(rest),
        Some("terminal") => {
            eprintln!("Usage: open0 terminal DEVICE on|off");
            2
        }
        Some("status") => cli::status(),
        Some("config") => cli::config(rest),
        Some("install-service") => units::install(rest),
        Some("uninstall-service") => units::uninstall(rest),
        Some("--version" | "version") => {
            println!("open0 {}", env!("CARGO_PKG_VERSION"));
            0
        }
        Some("get-openh264") => open0_linux::screen::get_openh264(rest),
        Some("allow-screen") => open0_linux::screen::allow_screen(rest),
        Some("info") => {
            let d = system::this_device();
            println!("name: {}", system::host_name());
            println!("kind: {}", d.kind);
            println!("model: {}", d.model.unwrap_or_default());
            println!("os: {}", d.os.unwrap_or_default());
            0
        }
        None | Some("--help" | "-h") => {
            print!("{}", USAGE.replace("VERSION", env!("CARGO_PKG_VERSION")));
            0
        }
        Some(other) => {
            eprintln!("open0: unknown command {other:?}. Try open0 --help.");
            2
        }
    };
    std::process::exit(code);
}
