// SPDX-License-Identifier: Apache-2.0
//! `open0 serve`: the engine in the foreground, with shells as the user running it. Trusted
//! devices connect over Tailcat; `--pair` (or no device yet) opens a pairing link and QR code,
//! and the person here allows each device with the code it shows.
//!
//! Every session start and end is one line on stdout: under systemd that is the audit log.

use crate::{qr, system, vault::KeyFileVault};
use open0_host::engine::{SessionView, Snapshot};
use open0_host::{net::Tailcat, store::Store, Access, Event, Features, Host, Timing};
use open0_proto::SessionKind;
use open0_pty::{Account, Limits, ShellCommand, Shells};
use std::io::{BufRead, IsTerminal, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::time::Duration;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop(_: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

/// Ctrl-C and `systemctl stop` end shells and servers cleanly. Installed before Tailcat's Go
/// runtime loads, which then leaves these signals to us. No SA_RESTART: a prompt waiting on
/// stdin is interrupted.
fn catch_stop_signals() {
    for sig in [libc::SIGINT, libc::SIGTERM] {
        unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = on_stop as extern "C" fn(libc::c_int) as libc::sighandler_t;
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(sig, &action, std::ptr::null_mut());
        }
    }
}

struct Options {
    pair: bool,
    yes: bool,
    allow_root: bool,
    config: Option<PathBuf>,
    tailcat_lib: Option<PathBuf>,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut o = Options { pair: false, yes: false, allow_root: false, config: None, tailcat_lib: None };
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--pair" => o.pair = true,
            "--yes" => o.yes = true,
            "--allow-root" => o.allow_root = true,
            "--config" => o.config = Some(it.next().ok_or("--config needs a directory")?.into()),
            "--tailcat-lib" => o.tailcat_lib = Some(it.next().ok_or("--tailcat-lib needs a path")?.into()),
            other => return Err(format!("unknown option {other:?}")),
        }
    }
    Ok(o)
}

/// `$XDG_CONFIG_HOME/open0`, else `~/.config/open0`.
fn config_dir(account: &Account) -> PathBuf {
    match std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).filter(|p| p.is_absolute()) {
        Some(p) => p.join("open0"),
        None => account.home.join(".config/open0"),
    }
}

fn kind_text(kind: SessionKind) -> &'static str {
    match kind {
        SessionKind::Terminal => "a terminal",
        SessionKind::Screen => "the screen",
    }
}

fn via_text(s: &SessionView) -> &'static str {
    match s.access {
        Access::Help => "help",
        Access::Trusted => "connect",
    }
}

/// One line per session that started or ended since the last snapshot.
fn audit(before: &[SessionView], after: &[SessionView]) {
    for s in after.iter().filter(|s| !before.contains(s)) {
        println!("{} opened {} ({})", s.device_name, kind_text(s.kind), via_text(s));
    }
    for s in before.iter().filter(|s| !after.contains(s)) {
        println!("{} closed {} ({})", s.device_name, kind_text(s.kind), via_text(s));
    }
}

fn ask(question: &str) -> bool {
    print!("{question} [y/N] ");
    let _ = std::io::stdout().flush();
    let mut line = String::new();
    match std::io::stdin().lock().read_line(&mut line) {
        Ok(_) => line.trim().eq_ignore_ascii_case("y") || line.trim().eq_ignore_ascii_case("yes"),
        Err(_) => {
            println!();
            false
        }
    }
}

fn show_link(url: &str, host_name: &str) {
    println!("Scan this with Open0 on your iPhone, iPad or Mac, or send the link (it's secret until used):");
    if let Some(art) = qr::draw(url, std::io::stdout().is_terminal()) {
        print!("{art}");
    }
    println!("  {url}");
    println!("Waiting for a device to add {host_name} (5 minutes)…");
}

pub fn run(args: &[String]) -> i32 {
    let o = match parse(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("open0 serve: {e}. Try open0 help.");
            return 2;
        }
    };
    if unsafe { libc::geteuid() } == 0 && !o.allow_root {
        eprintln!(
            "open0 serve: refusing to run as root, since every paired device would get a root shell.\n\
             Run it as your own user (sudo works in the shell as usual), or pass --allow-root."
        );
        return 1;
    }
    catch_stop_signals();
    let lib = o.tailcat_lib.clone().or_else(|| std::env::var_os("TAILCAT_LIB").map(PathBuf::from));
    if let Err(e) = open0_tailcat::load(lib.as_deref()) {
        eprintln!("open0 serve: {e}\nPut libtailcat next to open0, or pass --tailcat-lib PATH.");
        return 1;
    }
    let account = match Account::current() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("open0 serve: {e}");
            return 1;
        }
    };
    let dir = o.config.clone().unwrap_or_else(|| config_dir(&account));
    let vault = match KeyFileVault::open(&dir.join("host.key")) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("open0 serve: couldn't open {}: {e}", dir.join("host.key").display());
            return 1;
        }
    };
    let store = Store::open(&dir.join("host.json"), Box::new(vault));
    let shells = Arc::new(Shells::new(ShellCommand::login_shell(&account), Limits::default()));
    let host_name = system::host_name();
    let (tx, rx) = mpsc::channel();
    let host = Host::new(
        Arc::new(Tailcat),
        Features::terminal(shells),
        store,
        host_name.clone(),
        system::this_device(),
        Timing::default(),
        move |e| {
            let _ = tx.send(e);
        },
    );
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("open0 serve: WARNING: running as root. Every paired device gets a root shell.");
    }
    if let Err(e) = host.start() {
        eprintln!("open0 serve: couldn't listen for trusted devices: {e}");
    }
    let devices = host.snapshot().trusted.len();
    println!("Open0 is running on {host_name} as {}. Shells open as this user. Ctrl-C stops it.", account.name);
    if devices > 0 {
        println!("{devices} trusted device(s) can open a terminal.");
    }
    if o.pair || devices == 0 {
        match host.open_pairing(Access::Trusted) {
            Ok(url) => show_link(&url, &host_name),
            Err(e) => eprintln!("open0 serve: couldn't open a pairing link: {e}"),
        }
    }

    let can_ask = std::io::stdin().is_terminal();
    let mut auto_allow = o.yes;
    // Whether the open link has been used: a used link closes too, and that needs no word.
    let mut link_used = false;
    let mut last: Snapshot = host.snapshot();
    while !STOP.load(Ordering::SeqCst) {
        let event = match rx.recv_timeout(Duration::from_millis(250)) {
            Ok(e) => e,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        };
        match event {
            Event::PairingRequest(p) => {
                link_used = true;
                println!("\"{}\" wants to connect. Code on that device: {}", p.name, p.code);
                let allow = if auto_allow {
                    println!("Allowed (--yes).");
                    auto_allow = false;
                    true
                } else if can_ask {
                    ask(&format!(
                        "Allow? It will be able to open a shell as you (user {}) whenever Open0 runs.",
                        account.name
                    ))
                } else {
                    println!("Not allowed: there is no terminal here to ask on.");
                    false
                };
                host.answer_pairing(p.id, allow);
                if allow {
                    println!("Paired. {} can open a terminal here while Open0 runs.", p.name);
                }
            }
            Event::Changed => {
                let now = host.snapshot();
                audit(&last.sessions, &now.sessions);
                if last.pairing.is_some() && now.pairing.is_none() {
                    if !link_used {
                        println!("The pairing link has expired. Run open0 serve --pair to add a device.");
                    }
                    link_used = false;
                }
                last = now;
            }
            Event::Error(text) => eprintln!("open0: {text}"),
        }
    }
    println!("Stopping: ending shells and sessions.");
    host.shut_down();
    // SIGKILL follows SIGHUP after a grace period: give it time before exiting.
    std::thread::sleep(Duration::from_millis(2200));
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn options() {
        let o = parse(&["--pair".into(), "--config".into(), "/tmp/x".into()]).unwrap();
        assert!(o.pair && !o.yes && o.config.as_deref() == Some(std::path::Path::new("/tmp/x")));
        assert!(parse(&["--config".into()]).is_err());
        assert!(parse(&["--nope".into()]).is_err());
    }
}
