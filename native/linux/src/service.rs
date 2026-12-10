// SPDX-License-Identifier: Apache-2.0
//! The service (`open0d`, and `open0 serve` in the foreground): the engine with shells, the
//! control socket, the audit log and the administrator's policy.
//!
//! The audit log is one line per thing that matters (a device added or removed, a session opened
//! or closed, help started or ended, the policy changed). Under systemd it goes to the journal.

use crate::control::{Conn, DeviceLine, Reply, Request, Status};
use crate::policy::{self, Policy};
use open0_host::engine::{DeviceRow, SessionView, Snapshot};
use open0_host::net::Net;
use open0_host::store::Store;
use open0_host::{Access, Desktop, Event, Features, Host, PairingPrompt, Terminals, Timing};
use open0_proto::{DeviceInfo, SessionKind};
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

pub type Log = Arc<dyn Fn(&str) + Send + Sync>;

pub struct Config {
    pub net: Arc<dyn Net>,
    pub store: Store,
    pub terminals: Arc<dyn Terminals>,
    /// The screen, where there is one (`desktop::LinuxDesktop`).
    pub desktop: Option<Arc<dyn Desktop>>,
    pub host_name: String,
    pub device: DeviceInfo,
    pub timing: Timing,
    /// The account shells run as, for messages.
    pub user: String,
    pub policy_path: PathBuf,
    pub log: Log,
}

/// What the CLI connection that runs `pair` or `help` hears.
enum OwnerMsg {
    Prompt(PairingPrompt),
    Changed,
    Client(Option<Request>),
}

struct Shared {
    host: OnceLock<Host>,
    user: String,
    timing: Timing,
    log: Log,
    owner: Mutex<Option<(u64, mpsc::Sender<OwnerMsg>)>>,
    owner_ids: AtomicU64,
    stopping: AtomicBool,
    policy: Mutex<Policy>,
}

#[derive(Clone)]
pub struct Service {
    shared: Arc<Shared>,
}

impl Service {
    /// Builds the engine and applies the policy. `start` begins listening.
    pub fn new(c: Config) -> Service {
        let (tx, rx) = mpsc::channel();
        let shared = Arc::new(Shared {
            host: OnceLock::new(),
            user: c.user,
            timing: c.timing,
            log: c.log,
            owner: Mutex::new(None),
            owner_ids: AtomicU64::new(0),
            stopping: AtomicBool::new(false),
            policy: Mutex::new(Policy::default()),
        });
        let host = Host::new(
            c.net,
            Features { desktop: c.desktop, terminals: Some(c.terminals) },
            c.store,
            c.host_name,
            c.device,
            c.timing,
            move |e| {
                let _ = tx.send(e);
            },
        );
        let _ = shared.host.set(host);
        let service = Service { shared };

        let mut watch = policy::Watch::new(c.policy_path);
        let (p, problem) = watch.read();
        service.apply_policy(p, problem, true);
        let s = service.clone();
        thread::spawn(move || s.event_loop(rx));
        let s = service.clone();
        thread::spawn(move || {
            while !s.shared.stopping.load(Ordering::SeqCst) {
                thread::sleep(Duration::from_secs(2));
                if let Some((p, problem)) = watch.changed() {
                    s.apply_policy(p, problem, false);
                }
            }
        });
        service
    }

    pub fn host(&self) -> &Host {
        self.shared.host.get().expect("set in new")
    }

    pub fn policy(&self) -> Policy {
        *self.shared.policy.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn log(&self, line: &str) {
        (self.shared.log)(line)
    }

    fn apply_policy(&self, p: Policy, problem: Option<String>, first: bool) {
        if let Some(problem) = problem {
            self.log(&format!("Policy: {problem}"));
        }
        let old = std::mem::replace(&mut *self.shared.policy.lock().unwrap_or_else(|e| e.into_inner()), p);
        if first || old != p {
            let what = p.describe();
            if !what.is_empty() || !first {
                let text = if what.is_empty() { "nothing is turned off".to_string() } else { what.join(", ") };
                self.log(&format!("Policy ({}): {text}.", policy::PATH));
            }
        }
        self.host().set_policy(p.engine);
    }

    /// Removes devices unused too long, and listens for trusted devices if there are any.
    pub fn start(&self) -> std::io::Result<()> {
        self.host().start()
    }

    /// Answers the CLI on `listener` until `stop`.
    pub fn serve_control(&self, listener: UnixListener) {
        let s = self.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                if s.shared.stopping.load(Ordering::SeqCst) {
                    break;
                }
                let Ok(stream) = stream else { continue };
                if !crate::control::peer_allowed(&stream) {
                    continue; // another user: the socket's 0600 should already have stopped them
                }
                let s = s.clone();
                thread::spawn(move || {
                    if let Ok(conn) = Conn::new(stream) {
                        s.handle(conn);
                    }
                });
            }
        });
    }

    /// Ends shells, sessions and servers.
    pub fn stop(&self) {
        self.shared.stopping.store(true, Ordering::SeqCst);
        if let Some((_, tx)) = self.shared.owner.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = tx.send(OwnerMsg::Client(None));
        }
        self.host().shut_down();
    }

    // MARK: Engine events and the audit log

    fn owner_send(&self, msg: OwnerMsg) -> bool {
        let owner = self.shared.owner.lock().unwrap_or_else(|e| e.into_inner());
        owner.as_ref().is_some_and(|(_, tx)| tx.send(msg).is_ok())
    }

    fn event_loop(&self, rx: mpsc::Receiver<Event>) {
        let mut last = self.host().snapshot();
        for event in rx {
            match event {
                Event::PairingRequest(p) => {
                    let (id, name) = (p.id, p.name.clone());
                    if !self.owner_send(OwnerMsg::Prompt(p)) {
                        self.log(&format!("\"{name}\" asked to connect, with nobody here to allow it."));
                        self.host().answer_pairing(id, false);
                    }
                }
                Event::Changed => {
                    let now = self.host().snapshot();
                    for line in audit(&last, &now) {
                        self.log(&line);
                    }
                    last = now;
                    self.owner_send(OwnerMsg::Changed);
                }
                Event::Error(text) => self.log(&text),
            }
        }
    }

    // MARK: Requests

    fn handle(&self, mut conn: Conn) {
        let Ok(Some(request)) = conn.recv::<Request>() else { return };
        let reply = match request {
            Request::Status => Reply::Status(self.status()),
            Request::Devices => Reply::Devices { devices: self.host().snapshot().trusted.iter().map(line).collect() },
            Request::Remove { device } => match self.find(&device) {
                Ok(d) => {
                    self.host().remove_device(&d.id);
                    Reply::Done { message: format!("Removed {}. Its shell, if it had one, has ended.", d.name) }
                }
                Err(e) => Reply::Error { message: e },
            },
            Request::Terminal { device, on } => match self.find(&device) {
                Ok(d) => {
                    self.host().set_device_terminal(&d.id, on);
                    self.log(&format!("{}: terminal {}.", d.name, if on { "on" } else { "off" }));
                    let message = match (on, self.policy().engine.terminal) {
                        (true, false) => {
                            format!("{} may open a terminal, but the policy keeps the terminal off here.", d.name)
                        }
                        (true, true) => format!("{} may open a terminal.", d.name),
                        (false, _) => format!("{} can't open a terminal now; its shell, if any, has ended.", d.name),
                    };
                    Reply::Done { message }
                }
                Err(e) => Reply::Error { message: e },
            },
            Request::Config { auto_revoke_days, name } => self.config(auto_revoke_days, name),
            Request::EndHelp => {
                let helper = self.host().snapshot().helper;
                self.host().end_help();
                Reply::Done {
                    message: helper.map_or("No help in progress.".into(), |n| format!("Ended help for {n}.")),
                }
            }
            Request::Pair { terminal } => return self.pairing(conn, Access::Trusted, terminal),
            Request::Help => return self.pairing(conn, Access::Help, true),
            Request::Answer { .. } => Reply::Error { message: "No device is waiting for an answer.".into() },
        };
        let _ = conn.send(&reply);
    }

    fn status(&self) -> Status {
        let snap = self.host().snapshot();
        let settings = self.host().settings();
        let policy = self.policy();
        Status {
            host_name: snap.host_name.clone(),
            user: self.shared.user.clone(),
            version: env!("CARGO_PKG_VERSION").into(),
            devices: snap.trusted.len(),
            sessions: snap.sessions.iter().map(session_text).collect(),
            listening: snap.trusted_listening,
            helper: snap.helper.clone(),
            pairing: snap.pairing.is_some(),
            auto_revoke_days: policy.engine.auto_revoke_days(settings.auto_revoke_days),
            policy: policy.describe(),
        }
    }

    fn config(&self, auto_revoke_days: Option<u32>, name: Option<String>) -> Reply {
        let mut said = Vec::new();
        if let Some(days) = auto_revoke_days {
            if days > 3650 {
                return Reply::Error { message: "Use at most 3650 days, or 0 for never.".into() };
            }
            self.host().update_settings(|s| s.auto_revoke_days = days);
            let now = self.policy().engine.auto_revoke_days(days);
            said.push(match now {
                0 => "Devices stay until you remove them.".to_string(),
                d if d != days => format!("Devices unused for {d} days are removed (the policy caps it)."),
                d => format!("Devices unused for {d} days are removed."),
            });
            self.host().remove_unused_devices();
        }
        if let Some(name) = name {
            self.host().rename_host(&name);
            said.push(format!("Devices see this computer as {}.", self.host().snapshot().host_name));
        }
        if said.is_empty() {
            let s = self.status();
            let message = format!("name: {}\nauto-revoke: {} days (0: never)", s.host_name, s.auto_revoke_days);
            return Reply::Done { message };
        }
        for line in &said {
            self.log(&format!("Config: {line}"));
        }
        Reply::Done { message: said.join("\n") }
    }

    /// A device by ID, or by name in any case.
    fn find(&self, which: &str) -> Result<DeviceRow, String> {
        let devices = self.host().snapshot().trusted;
        if let Some(d) = devices.iter().find(|d| d.id == which) {
            return Ok(d.clone());
        }
        let named: Vec<&DeviceRow> = devices.iter().filter(|d| d.name.eq_ignore_ascii_case(which.trim())).collect();
        match named.as_slice() {
            [d] => Ok((*d).clone()),
            [] => Err(format!("No device called \"{which}\". open0 devices lists them.")),
            _ => Err(format!("Several devices are called \"{which}\": use the ID from open0 devices --ids.")),
        }
    }

    // MARK: Pairing and help

    /// `pair` and `help`: this connection answers the device's request, and for help, holds it
    /// open; closing it ends the help.
    fn pairing(&self, mut conn: Conn, access: Access, terminal: bool) {
        let (id, rx) = {
            let mut owner = self.shared.owner.lock().unwrap_or_else(|e| e.into_inner());
            if owner.is_some() {
                let message = "Another open0 pair or open0 help is in progress. Finish it first.".into();
                let _ = conn.send(&Reply::Error { message });
                return;
            }
            let (tx, rx) = mpsc::channel();
            let id = self.shared.owner_ids.fetch_add(1, Ordering::SeqCst) + 1;
            *owner = Some((id, tx.clone()));
            // The CLI's answers and its leaving arrive on the same channel as the engine's news.
            if let Ok(stream) = conn.stream().try_clone() {
                thread::spawn(move || {
                    let mut reader = match Conn::new(stream) {
                        Ok(c) => c,
                        Err(_) => return,
                    };
                    loop {
                        match reader.recv::<Request>() {
                            Ok(Some(r)) => {
                                if tx.send(OwnerMsg::Client(Some(r))).is_err() {
                                    break;
                                }
                            }
                            _ => {
                                let _ = tx.send(OwnerMsg::Client(None));
                                break;
                            }
                        }
                    }
                });
            }
            (id, rx)
        };
        self.run_pairing(&mut conn, access, terminal, rx);
        let mut owner = self.shared.owner.lock().unwrap_or_else(|e| e.into_inner());
        if owner.as_ref().is_some_and(|(o, _)| *o == id) {
            *owner = None;
        }
        let _ = conn.stream().shutdown(std::net::Shutdown::Both);
    }

    fn run_pairing(&self, conn: &mut Conn, access: Access, terminal: bool, rx: mpsc::Receiver<OwnerMsg>) {
        let host = self.host();
        let before: Vec<String> = host.snapshot().trusted.into_iter().map(|d| d.id).collect();
        let url = match host.open_pairing_with(access, terminal) {
            Ok(url) => url,
            Err(e) => {
                let _ = conn.send(&Reply::Error { message: format!("Couldn't open a pairing link: {e}") });
                return;
            }
        };
        if conn.send(&Reply::Link { url, seconds: self.shared.timing.pairing_window.as_secs() }).is_err() {
            host.cancel_pairing();
            return;
        }
        let opened = Instant::now();
        let mut prompt: Option<(PairingPrompt, Instant)> = None;
        let mut allowed: Option<(String, Instant)> = None;
        let mut link_gone: Option<Instant> = None;
        // Help sessions open now, for news of them while helping.
        let mut helping: Option<(String, usize)> = None;

        loop {
            let msg = match rx.recv_timeout(Duration::from_millis(250)) {
                Ok(m) => Some(m),
                Err(mpsc::RecvTimeoutError::Timeout) => None,
                Err(mpsc::RecvTimeoutError::Disconnected) => Some(OwnerMsg::Client(None)),
            };
            match msg {
                Some(OwnerMsg::Prompt(p)) => {
                    if conn.send(&Reply::Prompt { name: p.name.clone(), code: p.code.clone() }).is_err() {
                        host.answer_pairing(p.id, false);
                    }
                    prompt = Some((p, Instant::now()));
                }
                Some(OwnerMsg::Client(Some(Request::Answer { allow }))) => {
                    let Some((p, _)) = prompt.take() else { continue };
                    let what = if access == Access::Help { "help" } else { "connect" };
                    self.log(&format!(
                        "\"{}\" ({what}) {} with code {}.",
                        p.name,
                        if allow { "allowed" } else { "declined" },
                        p.code
                    ));
                    host.answer_pairing(p.id, allow);
                    if !allow {
                        let _ = conn.send(&Reply::Declined { name: p.name });
                        return;
                    }
                    allowed = Some((p.name, Instant::now()));
                }
                Some(OwnerMsg::Client(Some(Request::EndHelp))) | Some(OwnerMsg::Client(None)) => {
                    if let Some((p, _)) = prompt.take() {
                        host.answer_pairing(p.id, false);
                    }
                    if allowed.is_none() && helping.is_none() {
                        host.cancel_pairing();
                    }
                    if access == Access::Help && (allowed.is_some() || helping.is_some()) {
                        host.end_help();
                        let _ = conn.send(&Reply::HelpEnded);
                    }
                    return;
                }
                Some(OwnerMsg::Client(Some(_))) => {}
                Some(OwnerMsg::Changed) | None => {
                    let snap = host.snapshot();
                    if let Some((name, count)) = helping.as_mut() {
                        if snap.helper.is_none() {
                            let _ = conn.send(&Reply::HelpEnded);
                            return;
                        }
                        let now = snap.sessions.iter().filter(|s| s.access == Access::Help).count();
                        if now != *count {
                            let reply = if now > *count {
                                Reply::SessionOpened { name: name.clone() }
                            } else {
                                Reply::SessionClosed { name: name.clone() }
                            };
                            *count = now;
                            if conn.send(&reply).is_err() {
                                host.end_help();
                                return;
                            }
                        }
                        continue;
                    }
                    if let Some((name, when)) = &allowed {
                        let added = snap.trusted.iter().find(|d| !before.contains(&d.id));
                        match (access, added, &snap.helper) {
                            (Access::Trusted, Some(d), _) => {
                                let _ = conn.send(&Reply::Paired { name: d.name.clone() });
                                return;
                            }
                            (Access::Help, _, Some(helper)) => {
                                let _ = conn.send(&Reply::HelpStarted { name: helper.clone() });
                                helping = Some((helper.clone(), 0));
                                allowed = None;
                                continue;
                            }
                            _ if when.elapsed() > Duration::from_secs(60) => {
                                let message = format!("Allowed {name}, but adding it failed. Try again.");
                                let _ = conn.send(&Reply::Error { message });
                                return;
                            }
                            _ => continue,
                        }
                    }
                    // The engine stops waiting for an answer on its own.
                    let answer_window = self.shared.timing.pairing_answer + Duration::from_secs(2);
                    if prompt.as_ref().is_some_and(|(_, at)| at.elapsed() > answer_window) {
                        let _ = conn.send(&Reply::Expired);
                        return;
                    }
                    if prompt.is_none() && snap.pairing.is_none() {
                        // Used (a request follows at once) or expired.
                        let gone = *link_gone.get_or_insert_with(Instant::now);
                        let expired = opened.elapsed() >= self.shared.timing.pairing_window;
                        if expired || gone.elapsed() > Duration::from_secs(10) {
                            let _ = conn.send(&Reply::Expired);
                            return;
                        }
                    }
                }
            }
        }
    }
}

fn line(d: &DeviceRow) -> DeviceLine {
    DeviceLine {
        id: d.id.clone(),
        name: d.name.clone(),
        kind: d.kind.clone(),
        last_used: d.last_used,
        connected: d.connected,
        terminal: d.terminal,
    }
}

fn session_text(s: &SessionView) -> String {
    let kind = match s.kind {
        SessionKind::Terminal => "terminal",
        SessionKind::Screen => "screen",
        SessionKind::Approve | SessionKind::Unknown => "other",
    };
    let via = match s.access {
        Access::Help => "help",
        Access::Trusted => "connect",
    };
    format!("{}: {kind} ({via})", s.device_name)
}

/// The audit lines for what changed between two snapshots.
pub fn audit(before: &Snapshot, after: &Snapshot) -> Vec<String> {
    let mut out = Vec::new();
    for d in after.trusted.iter().filter(|d| !before.trusted.iter().any(|b| b.id == d.id)) {
        let terminal = if d.terminal { "may open a terminal" } else { "terminal off" };
        out.push(format!("{} was added ({terminal}).", d.name));
    }
    for d in before.trusted.iter().filter(|d| !after.trusted.iter().any(|a| a.id == d.id)) {
        out.push(format!("{} was removed.", d.name));
    }
    if let (None, Some(h)) = (&before.helper, &after.helper) {
        out.push(format!("Help started for {h}."));
    }
    for s in after.sessions.iter().filter(|s| !before.sessions.contains(s)) {
        out.push(format!("{} opened.", session_text(s)));
    }
    for s in before.sessions.iter().filter(|s| !after.sessions.contains(s)) {
        out.push(format!("{} closed.", session_text(s)));
    }
    if let (Some(h), None) = (&before.helper, &after.helper) {
        out.push(format!("Help ended for {h}."));
    }
    out
}
