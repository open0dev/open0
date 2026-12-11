// SPDX-License-Identifier: Apache-2.0
//! The `open0` commands that talk to the running service over the control socket.

use crate::control::{self, Conn, Reply, Request};
use crate::qr;
use std::io::{BufRead, IsTerminal, Write};

/// Exit code when no service is running.
const NOT_RUNNING: i32 = 3;

fn connect() -> Result<Conn, i32> {
    control::connect(None).map_err(|_| {
        eprintln!(
            "Open0 isn't running for this user. Start it with `systemctl --user start open0` (after\n\
             `open0 install-service`), or run `open0 serve` in the foreground."
        );
        NOT_RUNNING
    })
}

/// Sends one request and prints the one reply.
fn one(request: Request, show: impl FnOnce(Reply) -> i32) -> i32 {
    let mut conn = match connect() {
        Ok(c) => c,
        Err(code) => return code,
    };
    if let Err(e) = conn.send(&request) {
        eprintln!("open0: {e}");
        return 1;
    }
    match conn.recv::<Reply>() {
        Ok(Some(Reply::Error { message })) => {
            eprintln!("{message}");
            1
        }
        Ok(Some(Reply::Done { message })) => {
            println!("{message}");
            0
        }
        Ok(Some(reply)) => show(reply),
        Ok(None) => {
            eprintln!("open0: the service closed the connection.");
            1
        }
        Err(e) => {
            eprintln!("open0: {e}");
            1
        }
    }
}

fn unexpected(reply: Reply) -> i32 {
    eprintln!("open0: unexpected answer {reply:?}");
    1
}

pub fn status() -> i32 {
    one(Request::Status, |r| {
        let Reply::Status(s) = r else { return unexpected(r) };
        println!("Open0 {} on {}, shells open as {}.", s.version, s.host_name, s.user);
        let listening = if s.listening { "listening" } else { "not listening" };
        println!("Trusted devices: {} ({listening}).", s.devices);
        if s.sessions.is_empty() {
            println!("Sessions: none.");
        } else {
            println!("Sessions: {}.", s.sessions.join("; "));
        }
        if let Some(h) = s.helper {
            println!("Helping: {h}.");
        }
        if s.pairing {
            println!("A pairing link is open.");
        }
        match s.auto_revoke_days {
            0 => println!("Devices stay until removed."),
            d => println!("Devices unused for {d} days are removed."),
        }
        if !s.policy.is_empty() {
            println!("Policy: {}.", s.policy.join(", "));
        }
        #[cfg(target_os = "linux")]
        screen_status();
        0
    })
}

/// What screen sharing needs on this computer, checked here (the CLI runs as the same user).
#[cfg(target_os = "linux")]
fn screen_status() {
    use crate::desktop::{encoder, lock, wayland, SessionEnv};
    let env = SessionEnv::find();
    println!("Desktop: {}.", crate::desktop::describe(&env));
    if encoder::load().is_err() {
        println!("Screen sharing needs OpenH264: run  open0 get-openh264");
    }
    if env.wayland && !wayland::screen_allowed() {
        println!("Screen sharing isn't allowed yet: run  open0 allow-screen  at the computer.");
    }
    match lock::locked() {
        Some(true) => println!("The desktop is locked: devices with a saved password can unlock it."),
        Some(false) => println!("The desktop is unlocked; devices with a saved password can unlock it when it locks."),
        None => println!("Can't tell whether the desktop is locked, so devices can't unlock it."),
    }
}

fn ago(secs: u64) -> String {
    let now = open0_host::store::now_secs();
    match now.saturating_sub(secs) / 86_400 {
        0 => "today".into(),
        1 => "yesterday".into(),
        d => format!("{d} days ago"),
    }
}

pub fn devices(args: &[String]) -> i32 {
    let ids = args.iter().any(|a| a == "--ids");
    one(Request::Devices, |r| {
        let Reply::Devices { devices } = r else { return unexpected(r) };
        if devices.is_empty() {
            println!("No devices yet. `open0 pair` adds one.");
            return 0;
        }
        let width = devices.iter().map(|d| d.name.chars().count()).max().unwrap_or(4).max(4);
        println!("{:width$}  {:8}  {:11}  {:8}  NOW", "NAME", "KIND", "LAST USED", "TERMINAL");
        for d in devices {
            let now = if d.connected { "connected" } else { "" };
            let terminal = if d.terminal { "on" } else { "off" };
            let kind = if d.kind.is_empty() { "-" } else { d.kind.as_str() };
            println!("{:width$}  {:8}  {:11}  {:8}  {now}", d.name, kind, ago(d.last_used), terminal);
            if ids {
                println!("{:width$}  {}", "", d.id);
            }
        }
        0
    })
}

pub fn remove(args: &[String]) -> i32 {
    let Some(device) = args.first() else {
        eprintln!("Usage: open0 remove DEVICE (a name from open0 devices, or its ID)");
        return 2;
    };
    one(Request::Remove { device: device.clone() }, unexpected)
}

pub fn terminal(args: &[String]) -> i32 {
    let on = match args.get(1).map(String::as_str) {
        Some("on") => true,
        Some("off") => false,
        _ => {
            eprintln!("Usage: open0 terminal DEVICE on|off");
            return 2;
        }
    };
    one(Request::Terminal { device: args[0].clone(), on }, unexpected)
}

pub fn end_help() -> i32 {
    one(Request::EndHelp, unexpected)
}

pub fn config(args: &[String]) -> i32 {
    let (mut days, mut name) = (None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match (a.as_str(), it.next()) {
            ("auto-revoke", Some(v)) => match v.parse::<u32>() {
                Ok(d) => days = Some(d),
                Err(_) => {
                    eprintln!("auto-revoke takes a number of days (0: never).");
                    return 2;
                }
            },
            ("name", Some(v)) => name = Some(v.clone()),
            _ => {
                eprintln!("Usage: open0 config [auto-revoke DAYS] [name NAME]");
                return 2;
            }
        }
    }
    one(Request::Config { auto_revoke_days: days, name }, unexpected)
}

fn ask(question: &str) -> bool {
    print!("{question} [y/N] ");
    let _ = std::io::stdout().flush();
    let mut line = String::new();
    match std::io::stdin().lock().read_line(&mut line) {
        Ok(_) => matches!(line.trim().to_ascii_lowercase().as_str(), "y" | "yes"),
        Err(_) => false,
    }
}

/// `open0 pair [--no-terminal]` and `open0 help`.
pub fn pair(args: &[String], help: bool) -> i32 {
    let (mut terminal, mut yes) = (true, false);
    for a in args {
        match a.as_str() {
            "--no-terminal" if !help => terminal = false,
            "--yes" => yes = true,
            other => {
                eprintln!("Unknown option {other:?}. Try open0 --help.");
                return 2;
            }
        }
    }
    let mut conn = match connect() {
        Ok(c) => c,
        Err(code) => return code,
    };
    let request = if help { Request::Help } else { Request::Pair { terminal } };
    if let Err(e) = conn.send(&request) {
        eprintln!("open0: {e}");
        return 1;
    }
    let user = crate::current_user();
    dialog(conn, help, terminal, yes, &user)
}

/// Shows the link, asks the person here about the device, and (for help) reports until it ends.
/// `yes` allows the first request without asking: for scripted tests only.
pub fn dialog(mut conn: Conn, help: bool, terminal: bool, mut yes: bool, user: &str) -> i32 {
    let can_ask = std::io::stdin().is_terminal();
    loop {
        let reply = match conn.recv::<Reply>() {
            Ok(Some(r)) => r,
            Ok(None) => {
                eprintln!("open0: the service stopped.");
                return 1;
            }
            Err(e) => {
                eprintln!("open0: {e}");
                return 1;
            }
        };
        match reply {
            Reply::Link { url, seconds } => {
                if help {
                    println!("Send this link to the person helping you, or have them scan it with Open0 (it's secret until used):");
                } else {
                    println!(
                        "Scan this with Open0 on your iPhone, iPad or Mac, or send the link (it's secret until used):"
                    );
                }
                if let Some(art) = qr::draw(&url, std::io::stdout().is_terminal()) {
                    print!("{art}");
                }
                println!("  {url}");
                println!("Waiting for a device ({} minutes). Ctrl-C cancels.", seconds.div_ceil(60));
            }
            Reply::Prompt { name, code } => {
                let verb = if help { "wants to help you" } else { "wants to connect" };
                println!("\"{name}\" {verb}. Code on that device: {code}");
                let question = if help {
                    format!(
                        "Get Help gives \"{name}\" a shell as you (user {user}) until you end it. They can run \
                         anything you can, without you seeing it. Allow?"
                    )
                } else if terminal {
                    format!("Allow? It will be able to open a shell as you (user {user}) whenever Open0 runs.")
                } else {
                    "Allow? It is added with its terminal off.".to_string()
                };
                let allow = if yes {
                    println!("{question} yes (--yes)");
                    yes = false;
                    true
                } else if can_ask {
                    ask(&question)
                } else {
                    println!("Not allowed: there is no terminal here to ask on.");
                    false
                };
                if conn.send(&Request::Answer { allow }).is_err() {
                    return 1;
                }
            }
            Reply::Paired { name } => {
                if terminal {
                    println!("Paired. {name} can open a terminal here while Open0 runs.");
                } else {
                    println!("Paired, with its terminal off. `open0 terminal \"{name}\" on` turns it on.");
                }
                return 0;
            }
            Reply::Declined { name } => {
                println!("{name} wasn't allowed.");
                return 1;
            }
            Reply::Expired => {
                println!("The link has expired, or was used without an answer here. Run this again for a new one.");
                return 1;
            }
            Reply::HelpStarted { name } => {
                println!(
                    "{name} can help now. They get a shell as {user} when they open Terminal. Ctrl-C ends the help."
                );
            }
            Reply::SessionOpened { name } => println!("{name} has a shell open as {user}."),
            Reply::SessionClosed { name } => {
                println!("{name} closed the terminal. They can come back until the help ends.")
            }
            Reply::HelpEnded => {
                println!("Help ended. Their access and shell are gone.");
                return 0;
            }
            Reply::Error { message } => {
                eprintln!("{message}");
                return 1;
            }
            other => return unexpected(other),
        }
    }
}
