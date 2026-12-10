// SPDX-License-Identifier: Apache-2.0
//! `open0d` (the service, for systemd) and `open0 serve` (the same in the foreground, which also
//! pairs a device on this terminal the first time, or with `--pair`).

use crate::service::{Config, Service};
use crate::{cli, control, policy, system, vault::KeyFileVault};
use open0_host::{net::Tailcat, store::Store, Timing};
use open0_pty::{Account, Limits, ShellCommand, Shells};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop(_: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

/// Ctrl-C and `systemctl stop` end shells and servers cleanly. Installed before Tailcat's Go
/// runtime loads, which then leaves these signals to us.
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

#[derive(Debug, Default, PartialEq)]
struct Options {
    pair: bool,
    yes: bool,
    allow_root: bool,
    config: Option<PathBuf>,
    tailcat_lib: Option<PathBuf>,
    no_screen: bool,
}

fn parse(args: &[String], serve: bool) -> Result<Options, String> {
    let mut o = Options::default();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--pair" if serve => o.pair = true,
            "--yes" if serve => o.yes = true,
            "--allow-root" => o.allow_root = true,
            "--no-screen" => o.no_screen = true,
            "--config" => o.config = Some(it.next().ok_or("--config needs a directory")?.into()),
            "--tailcat-lib" => o.tailcat_lib = Some(it.next().ok_or("--tailcat-lib needs a path")?.into()),
            other => return Err(format!("unknown option {other:?}")),
        }
    }
    Ok(o)
}

/// The screen, unless `--no-screen` or the policy turns it off. Found again at each session, so
/// a service started before anyone signed in shares the desktop once someone does.
#[cfg(target_os = "linux")]
fn desktop(o: &Options, log: &crate::service::Log) -> Option<Arc<dyn open0_host::Desktop>> {
    if o.no_screen {
        return None;
    }
    let log = log.clone();
    let env = crate::desktop::SessionEnv::find();
    log(&format!("Screen: {}.", crate::desktop::describe(&env)));
    Some(Arc::new(crate::desktop::LinuxDesktop::new(Arc::new(move |l: &str| log(l)))))
}

#[cfg(not(target_os = "linux"))]
fn desktop(_: &Options, _: &crate::service::Log) -> Option<Arc<dyn open0_host::Desktop>> {
    None
}

/// `$XDG_CONFIG_HOME/open0`, else `~/.config/open0`.
fn config_dir(account: &Account) -> PathBuf {
    match std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).filter(|p| p.is_absolute()) {
        Some(p) => p.join("open0"),
        None => account.home.join(".config/open0"),
    }
}

/// Runs until stopped. `serve`: in the foreground, pairing on this terminal.
pub fn run(args: &[String], serve: bool) -> i32 {
    let me = if serve { "open0 serve" } else { "open0d" };
    let o = match parse(args, serve) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("{me}: {e}. Try open0 --help.");
            return 2;
        }
    };
    let (policy, problem) = policy::Policy::load(std::path::Path::new(policy::PATH));
    if unsafe { libc::geteuid() } == 0 {
        if !o.allow_root {
            eprintln!(
                "{me}: refusing to run as root, since every paired device would get a root shell.\n\
                 Run it as your own user (sudo works in the shell as usual), or pass --allow-root."
            );
            return 1;
        }
        if !policy.allow_root {
            eprintln!("{me}: {} says never to run as root.", policy::PATH);
            return 1;
        }
    }
    if let Some(problem) = &problem {
        eprintln!("{me}: {problem}");
    }
    // First, so a second copy stops here, before it touches the store or Tailcat.
    let control_dir = control::service_dir();
    let listener = match control::bind(&control_dir) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("{me}: {e}");
            return 1;
        }
    };
    catch_stop_signals();
    let lib = o.tailcat_lib.clone().or_else(|| std::env::var_os("TAILCAT_LIB").map(PathBuf::from));
    if let Err(e) = open0_tailcat::load(lib.as_deref()) {
        eprintln!("{me}: {e}\nPut libtailcat next to open0, or pass --tailcat-lib PATH.");
        return 1;
    }
    let account = match Account::current() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{me}: {e}");
            return 1;
        }
    };
    let dir = o.config.clone().unwrap_or_else(|| config_dir(&account));
    let vault = match KeyFileVault::open(&dir.join("host.key")) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("{me}: couldn't open {}: {e}", dir.join("host.key").display());
            return 1;
        }
    };
    let host_name = system::host_name();
    let log: crate::service::Log = Arc::new(|line: &str| {
        let mut out = std::io::stdout().lock();
        let _ = writeln!(out, "{line}");
        let _ = out.flush();
    });
    let service = Service::new(Config {
        net: Arc::new(Tailcat),
        store: Store::open(&dir.join("host.json"), Box::new(vault)),
        terminals: Arc::new(Shells::new(ShellCommand::login_shell(&account), Limits::default())),
        host_name: host_name.clone(),
        device: system::this_device(),
        timing: Timing::default(),
        user: account.name.clone(),
        policy_path: policy::PATH.into(),
        log: log.clone(),
        desktop: desktop(&o, &log),
    });
    if unsafe { libc::geteuid() } == 0 {
        println!("WARNING: running as root. Every paired device gets a root shell.");
    }
    if let Err(e) = service.start() {
        eprintln!("{me}: couldn't listen for trusted devices: {e}");
    }
    service.serve_control(listener);
    let devices = service.host().snapshot().trusted.len();
    let stop_how = if serve { "Ctrl-C stops it" } else { "`systemctl --user stop open0` stops it" };
    println!("Open0 is running on {host_name} as {}. Shells open as this user. {stop_how}.", account.name);
    if devices > 0 {
        println!("{devices} trusted device(s) can connect.");
    }
    if serve && (o.pair || devices == 0) {
        let (yes, user, dir) = (o.yes, account.name.clone(), control_dir.clone());
        std::thread::spawn(move || {
            let mut conn = match control::connect(Some(&dir)) {
                Ok(c) => c,
                Err(e) => return eprintln!("open0 serve: {e}"),
            };
            if conn.send(&control::Request::Pair { terminal: true }).is_ok() {
                cli::dialog(conn, false, true, yes, &user);
            }
        });
    } else if devices == 0 {
        println!("No devices yet. Run `open0 pair` to add one.");
    }

    while !STOP.load(Ordering::SeqCst) {
        std::thread::sleep(Duration::from_millis(250));
    }
    println!("Stopping: ending shells and sessions.");
    service.stop();
    // SIGKILL follows SIGHUP after a grace period: give it time before exiting.
    std::thread::sleep(Duration::from_millis(2200));
    let _ = std::fs::remove_file(control_dir.join(control::SOCKET));
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn options() {
        let o = parse(&["--pair".into(), "--config".into(), "/tmp/x".into()], true).unwrap();
        assert!(o.pair && !o.yes && o.config.as_deref() == Some(std::path::Path::new("/tmp/x")));
        assert!(parse(&["--config".into()], true).is_err());
        assert!(parse(&["--nope".into()], true).is_err());
        assert!(parse(&["--pair".into()], false).is_err(), "open0d doesn't pair on a terminal");
        assert!(parse(&["--allow-root".into()], false).unwrap().allow_root);
    }
}
