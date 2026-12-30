// SPDX-License-Identifier: Apache-2.0
//! The host engine: pairing, Get Help, trusted devices, and screen and terminal sessions. The
//! same protocol as the Mac's `HostServer`, over Tailcat only. A computer offers a screen
//! (`Desktop`), terminals (`Terminals`), or both; it refuses what it doesn't offer.
//!
//! - **Trusted (Connect):** one long-lived Tailcat server whose allowlist holds the trusted
//!   devices' keys. Its identity and relay region are kept, so its address never changes.
//!   Removing a device restarts it (Tailcat can't take a key off a running server).
//! - **Get Help:** each help gets its own Tailcat server, allowing only that device. Ending the
//!   help closes the server and forgets its key and the device, so nothing is left to revoke.
//!
//! Every call into the network blocks, so each listener and connection has its own thread.

use crate::net::{FrameReader, Keys, Listener, Net, Sender, Server, ServerConfig, Stream};
use crate::store::{now_secs, Store, TrustedDevice};
use open0_proto::crypto::{self, host_proof, session as session_auth};
use open0_proto::pairing::PairingInvite;
use open0_proto::unlock::{LockState, UnlockKey, UnlockOutcome, UnlockReady, UnlockRequest, UnlockResult};
use open0_proto::wire::{MAX_FRAME, MAX_PING, MAX_UNKNOWN_PEER_FRAME};
use open0_proto::*;
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Access {
    /// One time: ends with the session.
    Help,
    /// Lasting, like a paired Mac.
    Trusted,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairingPrompt {
    pub id: u64,
    pub access: Access,
    pub name: String,
    /// The 4 digits the device shows too.
    pub code: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// Something in `snapshot()` changed.
    Changed,
    /// A device wants to pair. Answer with `answer_pairing` within 90 seconds.
    PairingRequest(PairingPrompt),
    Error(String),
}

/// Screen and input on this computer.
pub trait Desktop: Send + Sync {
    fn displays(&self) -> Vec<DisplayInfo>;
    fn input(&self, event: &InputEvent, command_as_control: bool);
    /// Starts sending `videoFormat` and `videoFrame` through `out`, which returns false once
    /// the session is gone.
    fn start_video(&self, out: VideoOut) -> Box<dyn Video>;
    /// Whether the screen can be shared right now. A Linux desktop isn't while nobody is signed
    /// in to it; sessions are then refused and the host says it has no screen.
    fn available(&self) -> bool {
        true
    }
    /// Why the screen can't be shared now, said to the device that asks. None: nobody is signed in.
    fn unavailable_reason(&self) -> Option<String> {
        None
    }
    /// Whether the desktop is locked, on a host that can unlock it with the account's password.
    /// None: it can't, and devices aren't offered to.
    fn locked(&self) -> Option<bool> {
        None
    }
    /// Unlocks the desktop if `password` is the signed-in account's. May take a few seconds.
    fn unlock(&self, _password: &str) -> UnlockOutcome {
        UnlockOutcome::Refused
    }
}

/// Sends one message to the session. Returns false once the session is gone. May block while
/// the client is slow, which is how a busy terminal slows down instead of filling memory.
pub type Out = Arc<dyn Fn(MessageType, Vec<u8>) -> bool + Send + Sync>;
pub type VideoOut = Out;

/// Shells on this computer (a PTY on Linux). A shell outlives the session that opened it: a
/// device that drops and comes back re-attaches to the shell it left, under the same key.
pub trait Terminals: Send + Sync {
    /// Opens the shell for `key`, or re-attaches to it. Through `out` it sends `terminalReplay`
    /// (earlier output) on re-attach, then `terminalData`, and `terminalExit` when the shell ends.
    /// A newer attach replaces an older one for the same key.
    fn attach(&self, key: &str, size: TerminalSize, out: Out) -> io::Result<Box<dyn Terminal>>;
    /// Ends the shell for `key`, if any: its device was removed or its help ended.
    fn end(&self, key: &str);
    /// Ends every shell. Called on shut down.
    fn end_all(&self);
}

/// One session's hold on a shell. Dropping it without `detach` is the same as `detach`.
pub trait Terminal: Send {
    fn write(&self, data: &[u8]);
    fn resize(&self, size: TerminalSize);
    /// The session ended. The shell keeps running for the device to come back to.
    fn detach(&self);
}

/// What this computer offers. A server has terminals and no desktop; the Windows app has a
/// desktop and (for now) no terminals.
#[derive(Clone, Default)]
pub struct Features {
    pub desktop: Option<Arc<dyn Desktop>>,
    pub terminals: Option<Arc<dyn Terminals>>,
}

impl Features {
    /// The desktop, if it can be shared right now.
    pub fn screen_now(&self) -> Option<&Arc<dyn Desktop>> {
        self.desktop.as_ref().filter(|d| d.available())
    }
    pub fn screen(desktop: Arc<dyn Desktop>) -> Self {
        Features { desktop: Some(desktop), terminals: None }
    }
    pub fn terminal(terminals: Arc<dyn Terminals>) -> Self {
        Features { desktop: None, terminals: Some(terminals) }
    }
}

/// What this computer's administrator allows (on Linux, `/etc/open0/policy.json`). A policy only
/// ever takes away: the default allows everything the app offers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Policy {
    /// Terminal sessions. Off ends every shell and refuses new ones.
    pub terminal: bool,
    /// Get Help. Off refuses new help and ends one in progress.
    pub help: bool,
    /// Trusted devices unused this long are removed, whatever the setting says. `None` or 0: the setting decides.
    pub max_auto_revoke_days: Option<u32>,
}

impl Default for Policy {
    fn default() -> Self {
        Policy { terminal: true, help: true, max_auto_revoke_days: None }
    }
}

impl Policy {
    /// The auto-revoke days in force: the setting, capped by the policy. 0 means never.
    pub fn auto_revoke_days(&self, setting: u32) -> u32 {
        match self.max_auto_revoke_days {
            None | Some(0) => setting,
            Some(max) if setting == 0 => max,
            Some(max) => setting.min(max),
        }
    }
}

/// The key a device's shell lives under.
pub fn terminal_key(device_id: &str) -> String {
    format!("device:{device_id}")
}

pub trait Video: Send {
    fn request_keyframe(&self);
    fn set_quality(&self, level: QualityLevel);
    /// Whether the picture shows the pointer. It does until told otherwise.
    fn set_pointer(&self, shown: bool);
    fn stop(&self);
}

/// For desktops that can't capture yet.
pub struct NoVideo;

impl Video for NoVideo {
    fn request_keyframe(&self) {}
    fn set_quality(&self, _: QualityLevel) {}
    fn set_pointer(&self, _: bool) {}
    fn stop(&self) {}
}

/// How long things wait. Tests shorten them.
#[derive(Clone, Copy, Debug)]
pub struct Timing {
    pub pairing_window: Duration,
    pub pairing_answer: Duration,
    /// Unauthenticated connections must finish the handshake within this.
    pub handshake: Duration,
    /// A session with no message for this long ends (clients ping every second).
    pub idle: Duration,
    /// After a help session ends, how long the helper may take to come back.
    pub help_grace: Duration,
    /// After pairing for help, how long the helper may take to connect the first time.
    pub help_first_connect: Duration,
    /// How long a spent pairing server stays after its answer, so the answer reaches the device.
    pub pairing_linger: Duration,
}

/// Closes a server a little after it's dropped.
struct CloseLater(Arc<dyn Server>, Duration);

impl Drop for CloseLater {
    fn drop(&mut self) {
        let (server, after) = (self.0.clone(), self.1);
        thread::spawn(move || {
            thread::sleep(after);
            server.close();
        });
    }
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            pairing_window: Duration::from_secs(5 * 60),
            pairing_answer: Duration::from_secs(90),
            handshake: Duration::from_secs(30),
            idle: Duration::from_secs(20),
            help_grace: Duration::from_secs(120),
            help_first_connect: Duration::from_secs(10 * 60),
            pairing_linger: Duration::from_secs(3),
        }
    }
}

// MARK: Snapshot for the UI

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceRow {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub last_used: u64,
    pub connected: bool,
    /// May open a terminal.
    pub terminal: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairingView {
    pub access: Access,
    /// The link to send. Secret until used: anyone holding it can ask to pair.
    pub url: String,
    pub seconds_left: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionView {
    pub device_name: String,
    pub access: Access,
    pub kind: SessionKind,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Snapshot {
    pub host_name: String,
    pub trusted: Vec<DeviceRow>,
    pub pairing: Option<PairingView>,
    /// Name of the helper while a Get Help is active.
    pub helper: Option<String>,
    /// The screen session, else the first terminal session.
    pub session: Option<SessionView>,
    /// Every open session, screen first.
    pub sessions: Vec<SessionView>,
    pub trusted_listening: bool,
}

// MARK: State

struct PairingWindow {
    id: u64,
    access: Access,
    token: Vec<u8>,
    server: Arc<dyn Server>,
    url: String,
    expires: Instant,
    /// Whether the device added through this link may open a terminal.
    terminal: bool,
}

struct Help {
    /// Each help answers with its own host ID, so the helper's list never mixes it up with
    /// this PC's trusted entry, or with an earlier help an older client didn't forget.
    host_id: String,
    device_id: String,
    name: String,
    secret: Vec<u8>,
    server: Arc<dyn Server>,
    /// Bumped on every session start and end, so a stale timer does nothing.
    generation: u64,
}

struct ActiveSession {
    id: u64,
    device_id: String,
    name: String,
    access: Access,
    kind: SessionKind,
    sender: Sender,
}

/// Who may unlock in a screen session, and what the sealed password is bound to.
struct UnlockContext {
    device_id: String,
    name: String,
    host_id: String,
}

struct State {
    store: Store,
    trusted: Option<Arc<dyn Server>>,
    trusted_address: Option<String>,
    pairing: Option<PairingWindow>,
    prompt: Option<(u64, mpsc::Sender<bool>)>,
    help: Option<Help>,
    /// At most one screen session, and one terminal session per device.
    sessions: Vec<ActiveSession>,
    next_id: u64,
}

impl State {
    fn id(&mut self) -> u64 {
        self.next_id += 1;
        self.next_id
    }
}

struct Inner {
    net: Arc<dyn Net>,
    features: Features,
    /// "PC" on Windows, "computer" elsewhere, for messages the other end shows.
    noun: &'static str,
    events: Box<dyn Fn(Event) + Send + Sync>,
    host_name: String,
    device: DeviceInfo,
    timing: Timing,
    policy: Mutex<Policy>,
    state: Mutex<State>,
    /// Serializes starting and restarting the trusted server, which blocks.
    trusted_start: Mutex<()>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Via {
    Pairing(u64),
    Trusted,
    Help,
}

#[derive(Clone)]
pub struct Host {
    inner: Arc<Inner>,
}

fn other(msg: impl Into<String>) -> io::Error {
    io::Error::other(msg.into())
}

/// A device name as sent by the other end, safe to show: no control characters, at most 40 characters.
pub fn safe_name(name: &str) -> String {
    let cleaned: String = name.chars().filter(|c| !c.is_control()).take(40).collect();
    let t = cleaned.trim();
    if t.is_empty() {
        "Device".into()
    } else {
        t.to_string()
    }
}

impl Host {
    pub fn new(
        net: Arc<dyn Net>,
        features: Features,
        store: Store,
        host_name: String,
        device: DeviceInfo,
        timing: Timing,
        events: impl Fn(Event) + Send + Sync + 'static,
    ) -> Self {
        let state = State {
            store,
            trusted: None,
            trusted_address: None,
            pairing: None,
            prompt: None,
            help: None,
            sessions: Vec::new(),
            next_id: 0,
        };
        Host {
            inner: Arc::new(Inner {
                net,
                noun: if device.kind == "pc" { "PC" } else { "computer" },
                features,
                events: Box::new(events),
                host_name,
                device,
                timing,
                policy: Mutex::new(Policy::default()),
                state: Mutex::new(state),
                trusted_start: Mutex::new(()),
            }),
        }
    }

    /// Removes devices unused too long and starts listening for trusted devices, if there are any.
    /// Blocks while the server registers.
    pub fn start(&self) -> io::Result<()> {
        self.inner.sweep_expired();
        // Devices also go while the computer stays on: check every hour.
        let weak = Arc::downgrade(&self.inner);
        thread::spawn(move || loop {
            thread::sleep(Duration::from_secs(3600));
            match weak.upgrade() {
                Some(inner) => inner.sweep_expired(),
                None => break,
            }
        });
        let any = !self.inner.lock().store.state.devices.is_empty();
        if any {
            self.inner.start_trusted()?;
        }
        Ok(())
    }

    /// Removes trusted devices unused longer than the auto-revoke days now. `start` does this,
    /// then every hour.
    pub fn remove_unused_devices(&self) {
        self.inner.sweep_expired();
    }

    pub fn policy(&self) -> Policy {
        *self.inner.policy.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Applies the administrator's policy: what it turns off ends now.
    pub fn set_policy(&self, policy: Policy) {
        let old = std::mem::replace(&mut *self.inner.policy.lock().unwrap_or_else(|e| e.into_inner()), policy);
        if old == policy {
            return;
        }
        if !policy.terminal {
            {
                let s = self.inner.lock();
                for a in s.sessions.iter().filter(|a| a.kind == SessionKind::Terminal) {
                    a.sender.close();
                }
            }
            if let Some(t) = &self.inner.features.terminals {
                t.end_all();
            }
        }
        if !policy.help {
            let help_link = self.inner.lock().pairing.as_ref().is_some_and(|p| p.access == Access::Help);
            if help_link {
                self.cancel_pairing();
            }
            self.end_help();
        }
        if policy.max_auto_revoke_days != old.max_auto_revoke_days {
            self.inner.sweep_expired();
        }
        self.inner.emit(Event::Changed);
    }

    /// Lets a trusted device open terminals, or not. Off also ends its shell.
    pub fn set_device_terminal(&self, id: &str, on: bool) {
        {
            let mut s = self.inner.lock();
            let Some(d) = s.store.state.devices.iter_mut().find(|d| d.id == id) else { return };
            if d.terminal == on {
                return;
            }
            d.terminal = on;
            if !on {
                for a in s.sessions.iter().filter(|a| a.device_id == id && a.kind == SessionKind::Terminal) {
                    a.sender.close();
                }
            }
            self.inner.save(&s);
        }
        if !on {
            self.inner.end_terminal(id);
        }
        self.inner.emit(Event::Changed);
    }

    #[cfg(test)]
    pub(crate) fn unlock_key_count(&self) -> usize {
        self.inner.lock().store.state.unlock_keys.len()
    }

    pub fn snapshot(&self) -> Snapshot {
        let s = self.inner.lock();
        let mut sessions: Vec<&ActiveSession> = s.sessions.iter().collect();
        sessions.sort_by_key(|a| (a.kind != SessionKind::Screen, a.id));
        let sessions: Vec<SessionView> = sessions
            .into_iter()
            .map(|a| SessionView { device_name: a.name.clone(), access: a.access, kind: a.kind })
            .collect();
        Snapshot {
            host_name: self.inner.name(&s),
            trusted: s
                .store
                .state
                .devices
                .iter()
                .map(|d| DeviceRow {
                    id: d.id.clone(),
                    name: d.name.clone(),
                    kind: d.info.as_ref().map(|i| i.kind.clone()).unwrap_or_default(),
                    last_used: d.last_used,
                    connected: s.sessions.iter().any(|a| a.device_id == d.id),
                    terminal: d.terminal,
                })
                .collect(),
            pairing: s.pairing.as_ref().and_then(|p| {
                let left = p.expires.checked_duration_since(Instant::now())?;
                Some(PairingView { access: p.access, url: p.url.clone(), seconds_left: left.as_secs() })
            }),
            helper: s.help.as_ref().map(|h| h.name.clone()),
            session: sessions.first().cloned(),
            sessions,
            trusted_listening: s.trusted.is_some(),
        }
    }

    pub fn settings(&self) -> crate::store::Settings {
        self.inner.lock().store.state.settings.clone()
    }

    pub fn update_settings(&self, f: impl FnOnce(&mut crate::store::Settings)) {
        let mut s = self.inner.lock();
        f(&mut s.store.state.settings);
        self.inner.save(&s);
    }

    /// Opens a 5-minute, single-use pairing link on a throwaway Tailcat server. Blocks while
    /// the server registers. A new link replaces an open one; Get Help also ends any help in progress.
    pub fn open_pairing(&self, access: Access) -> io::Result<String> {
        self.open_pairing_with(access, true)
    }

    /// `open_pairing`, saying whether a device added for Connect may open terminals. A helper
    /// always may (it's what Get Help is for, on a computer with terminals).
    pub fn open_pairing_with(&self, access: Access, terminal: bool) -> io::Result<String> {
        if access == Access::Help && !self.policy().help {
            return Err(other(format!("Get Help is turned off on this {} by its administrator.", self.inner.noun)));
        }
        self.cancel_pairing();
        if access == Access::Help {
            self.end_help();
        }
        let (port, host_name) = {
            let s = self.inner.lock();
            (s.store.state.settings.port, self.inner.name(&s))
        };
        // Anyone holding the link can reach this server, but it only speaks the pairing protocol.
        let server = self.inner.net.server(&ServerConfig::default())?;
        let listener = server.listen(port)?;
        server.start()?;
        let address = server.address()?;
        let token = crypto::random_bytes(24);
        let url = PairingInvite {
            host_name,
            port,
            token: Some(token.clone()),
            pairing_tailcat_address: Some(address),
            tailscale_endpoint: None,
        }
        .url();

        let id = {
            let mut s = self.inner.lock();
            let id = s.id();
            let expires = Instant::now() + self.inner.timing.pairing_window;
            s.pairing =
                Some(PairingWindow { id, access, token, server: server.clone(), url: url.clone(), expires, terminal });
            id
        };
        self.inner.accept_loop(listener, Via::Pairing(id));
        let inner = self.inner.clone();
        thread::spawn(move || {
            thread::sleep(inner.timing.pairing_window);
            inner.close_pairing_if(id);
        });
        self.inner.emit(Event::Changed);
        Ok(url)
    }

    pub fn cancel_pairing(&self) {
        let (window, prompt) = {
            let mut s = self.inner.lock();
            (s.pairing.take(), s.prompt.take())
        };
        if let Some((_, tx)) = prompt {
            let _ = tx.send(false);
        }
        if let Some(w) = window {
            w.server.close();
            self.inner.emit(Event::Changed);
        }
    }

    pub fn answer_pairing(&self, id: u64, allow: bool) {
        let mut s = self.inner.lock();
        if s.prompt.as_ref().is_some_and(|(p, _)| *p == id) {
            if let Some((_, tx)) = s.prompt.take() {
                let _ = tx.send(allow);
            }
        }
    }

    /// Ends Get Help now: the session, the helper's access and its server.
    pub fn end_help(&self) {
        self.inner.end_help_if(None);
    }

    /// Ends every session. For Get Help that also ends the help. Shells keep running.
    pub fn disconnect(&self) {
        let help = {
            let s = self.inner.lock();
            for a in &s.sessions {
                a.sender.close();
            }
            s.sessions.iter().any(|a| a.access == Access::Help)
        };
        if help {
            self.end_help();
        }
    }

    /// Removes a trusted device and restarts the trusted server without its key. Blocks while
    /// the server restarts, so call it off the UI thread.
    pub fn remove_device(&self, id: &str) {
        {
            let mut s = self.inner.lock();
            let before = s.store.state.devices.len();
            s.store.state.devices.retain(|d| d.id != id);
            if s.store.state.devices.len() == before {
                return;
            }
            s.store.state.unlock_keys.retain(|k| k.device_id != id);
            for a in s.sessions.iter().filter(|a| a.device_id == id) {
                a.sender.close();
            }
            self.inner.save(&s);
        }
        self.inner.end_terminal(id);
        self.inner.emit(Event::Changed);
        self.inner.restart_trusted();
    }

    /// Renames this computer for devices: they see the new name when they next connect.
    /// An empty name goes back to the computer's own name.
    pub fn rename_host(&self, name: &str) {
        let name = safe_name(name);
        let mut s = self.inner.lock();
        s.store.state.settings.host_name = (name != "Device" && name != self.inner.host_name).then_some(name);
        self.inner.save(&s);
        drop(s);
        self.inner.emit(Event::Changed);
    }

    /// Renames a trusted device on this computer only.
    pub fn rename_device(&self, id: &str, name: &str) {
        let name = safe_name(name);
        let mut s = self.inner.lock();
        let Some(d) = s.store.state.devices.iter_mut().find(|d| d.id == id) else { return };
        d.name = name.clone();
        for a in s.sessions.iter_mut().filter(|a| a.device_id == id) {
            a.name = name.clone();
        }
        self.inner.save(&s);
        drop(s);
        self.inner.emit(Event::Changed);
    }

    /// Closes every server. Call before quitting.
    pub fn shut_down(&self) {
        self.cancel_pairing();
        self.end_help();
        let trusted = {
            let mut s = self.inner.lock();
            s.trusted_address = None;
            s.trusted.take()
        };
        if let Some(t) = trusted {
            t.close();
        }
        if let Some(t) = &self.inner.features.terminals {
            t.end_all();
        }
    }

    /// The trusted server's address, for tests and diagnostics. Secret.
    pub fn trusted_address(&self) -> Option<String> {
        self.inner.lock().trusted_address.clone()
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The name devices see.
    fn name(&self, s: &State) -> String {
        s.store.state.settings.host_name.clone().unwrap_or_else(|| self.host_name.clone())
    }

    fn emit(&self, e: Event) {
        (self.events)(e)
    }

    fn policy(&self) -> Policy {
        *self.policy.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn revoke_days(&self, s: &State) -> u32 {
        self.policy().auto_revoke_days(s.store.state.settings.auto_revoke_days)
    }

    fn end_terminal(&self, device_id: &str) {
        if let Some(t) = &self.features.terminals {
            t.end(&terminal_key(device_id));
        }
    }

    fn save(&self, s: &State) {
        if let Err(e) = s.store.save() {
            self.emit(Event::Error(format!("Couldn't save settings: {e}")));
        }
    }

    // MARK: Servers

    fn start_trusted(self: &Arc<Self>) -> io::Result<()> {
        let _g = self.trusted_start.lock().unwrap_or_else(|e| e.into_inner());
        if self.lock().trusted.is_some() {
            return Ok(());
        }
        let saved = self.lock().store.state.trusted_keys.clone();
        let keys = match saved {
            Some(k) => k,
            None => {
                let k = self.net.generate_keys()?;
                let mut s = self.lock();
                s.store.state.trusted_keys = Some(k.clone());
                self.save(&s);
                k
            }
        };
        let (config, port) = {
            let s = self.lock();
            // Tailcat lets everyone in when the list is empty, so it never is: the key of
            // an identity nobody keeps stands in.
            let mut allowed = vec![self.net.generate_keys()?.public_key];
            allowed.extend(s.store.state.devices.iter().map(|d| d.tailcat_public_key.clone()));
            (server_config(&keys, s.store.state.region_id, allowed), s.store.state.settings.port)
        };
        let server = self.net.server(&config)?;
        let listener = server.listen(port)?;
        server.start()?;
        let address = server.address()?;
        {
            let mut s = self.lock();
            if s.store.state.region_id.is_none() {
                // Pin the region so the address (which encodes it) never changes.
                s.store.state.region_id = self.net.region_of(&address);
                self.save(&s);
            }
            s.trusted = Some(server);
            s.trusted_address = Some(address);
        }
        self.accept_loop(listener, Via::Trusted);
        self.emit(Event::Changed);
        Ok(())
    }

    /// Same identity and region, current allowlist. Stops listening when no device is left.
    fn restart_trusted(self: &Arc<Self>) {
        let (old, any) = {
            let mut s = self.lock();
            s.trusted_address = None;
            (s.trusted.take(), !s.store.state.devices.is_empty())
        };
        if let Some(old) = old {
            old.close();
        }
        if any {
            if let Err(e) = self.start_trusted() {
                self.emit(Event::Error(format!("Couldn't listen for trusted devices: {e}")));
            }
        }
        self.emit(Event::Changed);
    }

    fn accept_loop(self: &Arc<Self>, listener: Arc<dyn Listener>, via: Via) {
        let inner = self.clone();
        thread::spawn(move || {
            while let Ok(stream) = listener.accept() {
                if std::env::var_os("OPEN0_DEBUG").is_some() {
                    eprintln!("open0: accepted ({via:?})");
                }
                let inner = inner.clone();
                thread::spawn(move || inner.handle(stream, via));
            }
        });
    }

    fn close_pairing_if(&self, id: u64) {
        let window = {
            let mut s = self.lock();
            if s.pairing.as_ref().is_some_and(|p| p.id == id) {
                s.pairing.take()
            } else {
                None
            }
        };
        if let Some(w) = window {
            w.server.close();
            self.emit(Event::Changed);
        }
    }

    /// Ends the help in progress, or only the one at `generation` if given (for timers).
    fn end_help_if(&self, generation: Option<u64>) {
        let help = {
            let mut s = self.lock();
            let matches = s.help.as_ref().is_some_and(|h| generation.is_none_or(|g| h.generation == g));
            if !matches {
                return;
            }
            let help = s.help.take();
            if let Some(h) = &help {
                for a in s.sessions.iter().filter(|a| a.device_id == h.device_id) {
                    a.sender.close();
                }
            }
            help
        };
        if let Some(h) = help {
            // The helper's shell ends with the help.
            self.end_terminal(&h.device_id);
            // Closing the server drops its key and any stream on it: nothing is left to revoke.
            // A moment first, so the end of the session reaches the helper.
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_secs(2));
                h.server.close();
            });
            self.emit(Event::Changed);
        }
    }

    fn schedule_help_end(self: &Arc<Self>, generation: u64, after: Duration) {
        let inner = self.clone();
        thread::spawn(move || {
            thread::sleep(after);
            inner.end_help_if(Some(generation));
        });
    }

    fn sweep_expired(self: &Arc<Self>) {
        let removed = {
            let mut s = self.lock();
            let days = self.revoke_days(&s);
            let now = now_secs();
            let in_use: Vec<String> = s.sessions.iter().map(|a| a.device_id.clone()).collect();
            let (kept, gone): (Vec<_>, Vec<_>) = std::mem::take(&mut s.store.state.devices)
                .into_iter()
                .partition(|d| in_use.contains(&d.id) || !d.expired(days, now));
            s.store.state.devices = kept;
            let gone_ids: Vec<&str> = gone.iter().map(|d: &TrustedDevice| d.id.as_str()).collect();
            s.store.state.unlock_keys.retain(|k| !gone_ids.contains(&k.device_id.as_str()));
            if !gone.is_empty() {
                self.save(&s);
            }
            (gone, s.trusted.is_some())
        };
        let (gone, listening) = removed;
        for d in &gone {
            self.end_terminal(&d.id);
        }
        if !gone.is_empty() && listening {
            self.restart_trusted();
        }
    }

    // MARK: Connections

    fn handle(self: Arc<Self>, stream: Arc<dyn Stream>, via: Via) {
        let tx = Sender::new(stream.clone());
        let mut rx = FrameReader::new(stream.clone(), MAX_UNKNOWN_PEER_FRAME);
        let proven = Arc::new(AtomicBool::new(false));
        {
            // Unknown peers get a short while to prove who they are. Pairing waits on a person, so it gets longer.
            let (stream, proven) = (stream.clone(), proven.clone());
            let limit = match via {
                Via::Pairing(_) => self.timing.handshake + self.timing.pairing_answer,
                _ => self.timing.handshake,
            };
            thread::spawn(move || {
                thread::sleep(limit);
                if !proven.load(Ordering::SeqCst) {
                    stream.close();
                }
            });
        }
        let result = match via {
            Via::Pairing(id) => self.handle_pairing(&tx, &mut rx, id),
            Via::Trusted | Via::Help => self.handle_session(&tx, &mut rx, via, &proven),
        };
        if let Err(e) = result {
            if e.kind() != io::ErrorKind::BrokenPipe {
                eprintln!("open0: connection ended: {e}");
            }
        }
        proven.store(true, Ordering::SeqCst);
        stream.close();
    }

    fn refuse(tx: &Sender, reason: &str) -> io::Result<()> {
        eprintln!("open0: refused: {reason}");
        tx.send_json(MessageType::Refused, &Refused::new(reason))
    }

    fn handle_pairing(self: &Arc<Self>, tx: &Sender, rx: &mut FrameReader, window_id: u64) -> io::Result<()> {
        let Some(frame) = rx.next_frame()? else { return Ok(()) };
        if frame.kind != MessageType::PairRequest {
            return Self::refuse(tx, &format!("Open a pairing link to add this {}.", self.noun));
        }
        let req: PairRequest = frame.json().map_err(|e| other(e.to_string()))?;
        if req.protocol_version != PROTOCOL_VERSION {
            return Self::refuse(tx, "Version mismatch: update Open0 on both devices.");
        }
        // Single use: whatever happens next, this link is spent.
        let window = {
            let mut s = self.lock();
            let ok = s.pairing.as_ref().is_some_and(|w| {
                w.id == window_id && Instant::now() < w.expires && crypto::constant_time_eq(&req.token, &w.token)
            });
            if ok {
                s.pairing.take()
            } else {
                None
            }
        };
        let Some(window) = window else {
            return Self::refuse(tx, "This link is invalid or has expired. Ask for a new one.");
        };
        // The link is spent, so its server goes, but only once this exchange is over: closing it
        // drops this connection too, and the person may take a while to answer.
        let _close = CloseLater(window.server.clone(), self.timing.pairing_linger);
        self.emit(Event::Changed);
        let Some(key) = req.tailcat_public_key.clone().filter(|k| k.starts_with("nodekey:") && k.len() < 200) else {
            return Self::refuse(tx, "Missing device key.");
        };

        // The link could have been forwarded, so the person here decides, with the code the device shows.
        let name = safe_name(&req.device_name);
        let code = crypto::pairing_code(&window.token, &key);
        if !self.ask(window.access, &name, &code) {
            return Self::refuse(tx, &format!("This {} didn't allow this device.", self.noun));
        }

        let device_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let secret = crypto::random_bytes(32);
        let info = req.device.as_ref().map(DeviceInfo::checked);
        let (address, one_time) = match window.access {
            Access::Trusted => (self.add_trusted(&device_id, &name, &secret, &key, info, window.terminal)?, None),
            Access::Help => (self.start_help(&device_id, &name, &secret, &key)?, Some(true)),
        };
        let (host_id, port, host_name) = {
            let s = self.lock();
            (self.host_id(&s, window.access), s.store.state.settings.port, self.name(&s))
        };
        tx.send_json(
            MessageType::PairResponse,
            &PairResponse {
                host_id,
                host_name,
                device_id,
                device_secret: secret,
                routes: HostRoutes { tailcat_address: Some(address), tailscale_endpoint: None },
                port,
                hosts_terminal: Some(self.features.terminals.is_some()),
                hosts_screen: self.features.screen_now().is_none().then_some(false),
                device: Some(self.device.clone()),
                one_time,
            },
        )
    }

    fn ask(&self, access: Access, name: &str, code: &str) -> bool {
        let (tx, rx) = mpsc::channel();
        let prompt = {
            let mut s = self.lock();
            let id = s.id();
            if let Some((_, old)) = s.prompt.replace((id, tx)) {
                let _ = old.send(false);
            }
            PairingPrompt { id, access, name: name.into(), code: code.into() }
        };
        let id = prompt.id;
        self.emit(Event::PairingRequest(prompt));
        let allowed = rx.recv_timeout(self.timing.pairing_answer).unwrap_or(false);
        let mut s = self.lock();
        if s.prompt.as_ref().is_some_and(|(p, _)| *p == id) {
            s.prompt = None;
        }
        allowed
    }

    fn add_trusted(
        self: &Arc<Self>,
        id: &str,
        name: &str,
        secret: &[u8],
        key: &str,
        info: Option<DeviceInfo>,
        terminal: bool,
    ) -> io::Result<String> {
        {
            let mut s = self.lock();
            let now = now_secs();
            s.store.state.devices.push(TrustedDevice {
                id: id.into(),
                name: name.into(),
                secret: secret.to_vec(),
                tailcat_public_key: key.into(),
                paired_at: now,
                last_used: now,
                info,
                terminal,
            });
            self.save(&s);
        }
        // Starting reads the allowlist, so a fresh server already has the key.
        self.start_trusted()?;
        let s = self.lock();
        if let Some(server) = &s.trusted {
            server.allow(key)?;
        }
        self.emit(Event::Changed);
        s.trusted_address.clone().ok_or_else(|| other("not listening"))
    }

    fn start_help(self: &Arc<Self>, id: &str, name: &str, secret: &[u8], key: &str) -> io::Result<String> {
        let keys = self.net.generate_keys()?;
        let port = self.lock().store.state.settings.port;
        let server = self.net.server(&server_config(&keys, None, vec![key.to_string()]))?;
        let listener = server.listen(port)?;
        server.start()?;
        let address = server.address()?;
        let generation = {
            let mut s = self.lock();
            let id_ = s.id();
            if let Some(old) = s.help.replace(Help {
                host_id: uuid::Uuid::new_v4().to_string().to_uppercase(),
                device_id: id.into(),
                name: name.into(),
                secret: secret.to_vec(),
                server: server.clone(),
                generation: id_,
            }) {
                old.server.close();
            }
            id_
        };
        self.accept_loop(listener, Via::Help);
        self.schedule_help_end(generation, self.timing.help_first_connect);
        self.emit(Event::Changed);
        Ok(address)
    }

    fn handle_session(
        self: &Arc<Self>,
        tx: &Sender,
        rx: &mut FrameReader,
        via: Via,
        proven: &AtomicBool,
    ) -> io::Result<()> {
        let Some(frame) = rx.next_frame()? else { return Ok(()) };
        if frame.kind != MessageType::Hello {
            return Self::refuse(tx, "Expected hello.");
        }
        let hello: Hello = frame.json().map_err(|e| other(e.to_string()))?;
        if hello.protocol_version != PROTOCOL_VERSION {
            return Self::refuse(tx, "Version mismatch: update Open0 on both devices.");
        }
        let probe = hello.probe == Some(true);
        let screen = self.features.screen_now().cloned();
        let kind = match (hello.kind.unwrap_or(SessionKind::Screen), &self.features.terminals, &screen) {
            // No questions for a person here; a newer client's kind is refused the same way.
            (SessionKind::Approve | SessionKind::Unknown, _, _) => {
                let reason = format!("This {} doesn't ask questions on other devices.", self.noun);
                let refused = Refused { code: Some("notAsked".into()), ..Refused::new(reason) };
                return tx.send_json(MessageType::Refused, &refused);
            }
            (SessionKind::Terminal, None, _) => {
                let reason = format!("This {} doesn't offer a terminal.", self.noun);
                return tx
                    .send_json(MessageType::Refused, &Refused { no_terminal: Some(true), ..Refused::new(reason) });
            }
            // A probe only checks the way in, so it is answered with what this computer has.
            (SessionKind::Screen, _, None) if probe => SessionKind::Terminal,
            (SessionKind::Screen, _, None) if self.features.desktop.is_some() => {
                let reason =
                    self.features.desktop.as_ref().and_then(|d| d.unavailable_reason()).unwrap_or_else(|| {
                        format!("Nobody is signed in to this {}'s desktop. Use Terminal.", self.noun)
                    });
                return Self::refuse(tx, &reason);
            }
            (SessionKind::Screen, _, None) => {
                return Self::refuse(tx, &format!("This {} doesn't share its screen yet. Use Terminal.", self.noun));
            }
            (kind, _, _) => kind,
        };
        let not_paired = format!("This device isn't paired with this {}. Add it again.", self.noun);
        let access = if via == Via::Help { Access::Help } else { Access::Trusted };
        let device = hello.device_id.as_deref().and_then(|id| self.device_secret(id, access));
        let Some((device_id, name, secret)) = device else {
            return Self::refuse(tx, &not_paired);
        };

        let nonce = crypto::random_bytes(32);
        tx.send_json(
            MessageType::Challenge,
            &Challenge { protocol_version: PROTOCOL_VERSION, host_name: self.name(&self.lock()), nonce: nonce.clone() },
        )?;
        let Some(frame) = rx.next_frame()? else { return Ok(()) };
        let auth: Option<Auth> = (frame.kind == MessageType::Auth).then(|| frame.json().ok()).flatten();
        let ok = auth.is_some_and(|a| a.device_id == device_id && session_auth::verify(&a.mac, &secret, &nonce));
        if !ok {
            return Self::refuse(tx, &not_paired);
        }
        proven.store(true, Ordering::SeqCst);
        rx.set_limit(MAX_FRAME);
        if kind == SessionKind::Terminal && !probe {
            if !self.policy().terminal {
                let reason = format!("Terminal is turned off on this {} by its administrator.", self.noun);
                return Self::refuse(tx, &reason);
            }
            let off = access == Access::Trusted
                && self.lock().store.state.devices.iter().any(|d| d.id == device_id && !d.terminal);
            if off {
                return Self::refuse(tx, &format!("Terminal is off for this device. Turn it on on the {}.", self.noun));
            }
        }

        let (host_id, key, auto_revoke_days, host_name) = {
            let s = self.lock();
            (self.host_id(&s, access), s.store.state.signing_key(), self.revoke_days(&s), self.name(&s))
        };
        let host_proof = hello.host_nonce.as_deref().and_then(|n| host_proof::sign(&key, n, &host_id));
        let displays = match (&screen, kind) {
            (Some(d), SessionKind::Screen) => d.displays(),
            _ => Vec::new(),
        };
        // Only a paired device may unlock, never one helping out.
        let unlock = match (&screen, kind, access) {
            (Some(d), SessionKind::Screen, Access::Trusted) if d.locked().is_some() => {
                Some(UnlockContext { device_id: device_id.clone(), name: name.clone(), host_id: host_id.clone() })
            }
            _ => None,
        };
        tx.send_json(
            MessageType::AuthOk,
            &AuthOk {
                host_id,
                host_name,
                via: ConnectionMode::Tailcat,
                peer_description: Some(name.clone()),
                displays,
                auto_revoke_days: (access == Access::Trusted && auto_revoke_days > 0)
                    .then_some(i64::from(auto_revoke_days)),
                kind: Some(kind),
                accepts_quality: (kind == SessionKind::Screen).then_some(true),
                hosts_terminal: Some(self.features.terminals.is_some()),
                hosts_screen: self.features.screen_now().is_none().then_some(false),
                device: Some(self.device.clone()),
                host_key: host_proof.is_some().then(|| host_proof::public_key(&key).to_vec()),
                accepts_unlock: unlock.is_some().then_some(true),
                accepts_pointer: (kind == SessionKind::Screen).then_some(true),
                host_proof,
            },
        )?;
        self.touch(&device_id);
        if probe {
            return Ok(());
        }
        let size = hello.terminal_size.unwrap_or_default().clamped();
        self.run_session(tx, rx, device_id, name, access, kind, size, unlock)
    }

    /// The host ID a device of this kind sees: the help's own, or this PC's.
    fn host_id(&self, s: &State, access: Access) -> String {
        match (access, &s.help) {
            (Access::Help, Some(h)) => h.host_id.clone(),
            _ => s.store.state.host_id.clone(),
        }
    }

    /// (id, name, secret) of a device allowed on this kind of listener.
    fn device_secret(&self, id: &str, access: Access) -> Option<(String, String, Vec<u8>)> {
        let s = self.lock();
        match access {
            Access::Help => s
                .help
                .as_ref()
                .filter(|h| h.device_id == id)
                .map(|h| (h.device_id.clone(), h.name.clone(), h.secret.clone())),
            Access::Trusted => s
                .store
                .state
                .devices
                .iter()
                .find(|d| d.id == id)
                .map(|d| (d.id.clone(), d.name.clone(), d.secret.clone())),
        }
    }

    fn touch(&self, id: &str) {
        let mut s = self.lock();
        if let Some(d) = s.store.state.devices.iter_mut().find(|d| d.id == id) {
            d.last_used = now_secs();
            self.save(&s);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn run_session(
        self: &Arc<Self>,
        tx: &Sender,
        rx: &mut FrameReader,
        device_id: String,
        name: String,
        access: Access,
        kind: SessionKind,
        size: TerminalSize,
        unlock: Option<UnlockContext>,
    ) -> io::Result<()> {
        // One screen session at a time, and one terminal per device: a new one replaces the old, as on the Mac.
        let session_id = {
            let mut s = self.lock();
            let id = s.id();
            s.sessions.retain(|a| {
                let replaced = a.kind == kind && (kind == SessionKind::Screen || a.device_id == device_id);
                if replaced {
                    a.sender.close();
                }
                !replaced
            });
            s.sessions.push(ActiveSession { id, device_id: device_id.clone(), name, access, kind, sender: tx.clone() });
            if access == Access::Help {
                if let Some(h) = s.help.as_mut() {
                    h.generation = id; // cancels pending end timers
                }
            }
            id
        };
        self.emit(Event::Changed);

        let last = Arc::new(AtomicU64::new(0));
        let started = Instant::now();
        let done = Arc::new(AtomicBool::new(false));
        {
            // Liveness ends the session, never the shell.
            let (tx, last, done, idle) = (tx.clone(), last.clone(), done.clone(), self.timing.idle);
            thread::spawn(move || {
                while !done.load(Ordering::SeqCst) {
                    thread::sleep(idle.min(Duration::from_secs(1)));
                    let quiet = started.elapsed().saturating_sub(Duration::from_millis(last.load(Ordering::SeqCst)));
                    if quiet > idle {
                        tx.close();
                        break;
                    }
                }
            });
        }
        let heard = || last.store(started.elapsed().as_millis() as u64, Ordering::SeqCst);
        let out: Out = {
            let tx = tx.clone();
            Arc::new(move |kind, payload| tx.send(kind, &payload).is_ok())
        };
        let result = match (kind, &self.features.desktop, &self.features.terminals) {
            (SessionKind::Screen, Some(desktop), _) => self.screen_loop(tx, rx, desktop, out, heard, unlock),
            (SessionKind::Terminal, _, Some(terminals)) => {
                Self::terminal_loop(tx, rx, terminals, &terminal_key(&device_id), size, out, heard)
            }
            _ => Ok(()), // checked in handle_session
        };

        done.store(true, Ordering::SeqCst);
        let help_generation = {
            let mut s = self.lock();
            s.sessions.retain(|a| a.id != session_id);
            let still_on = s.sessions.iter().any(|a| a.device_id == device_id);
            let ends_help =
                access == Access::Help && !still_on && s.help.as_ref().is_some_and(|h| h.device_id == device_id);
            if ends_help {
                let generation = s.id();
                s.help.as_mut().expect("checked").generation = generation;
                Some(generation)
            } else {
                None
            }
        };
        if let Some(g) = help_generation {
            // Network blips: the helper may come back for a short while, then access ends.
            self.schedule_help_end(g, self.timing.help_grace);
        }
        self.emit(Event::Changed);
        result
    }

    fn screen_loop(
        self: &Arc<Self>,
        tx: &Sender,
        rx: &mut FrameReader,
        desktop: &Arc<dyn Desktop>,
        out: Out,
        heard: impl Fn(),
        unlock: Option<UnlockContext>,
    ) -> io::Result<()> {
        let mut video = desktop.start_video(out.clone());
        let command_as_control = self.lock().store.state.settings.command_as_control;
        let ended = Arc::new(AtomicBool::new(false));
        // Set once the desktop unlocks: its picture may have stopped while it was locked.
        let unlocked = Arc::new(AtomicBool::new(false));
        let nonce = crypto::random_bytes(32);
        if unlock.is_some() {
            let (desktop, tx, ended, nonce) = (desktop.clone(), tx.clone(), ended.clone(), nonce.clone());
            thread::spawn(move || {
                let mut last = None;
                while !ended.load(Ordering::SeqCst) {
                    let locked = desktop.locked();
                    if let Some(l) = locked.filter(|l| Some(*l) != last) {
                        if tx.send_json(MessageType::LockState, &LockState { locked: l, nonce: nonce.clone() }).is_err()
                        {
                            break;
                        }
                        last = Some(l);
                    }
                    thread::sleep(Duration::from_secs(1));
                }
            });
        }
        let mut unlock_used = false;
        let mut pointer_shown = true;
        let result = (|| -> io::Result<()> {
            while let Some(frame) = rx.next_frame()? {
                heard();
                if unlocked.swap(false, Ordering::SeqCst) {
                    video.stop();
                    video = desktop.start_video(out.clone());
                    video.set_pointer(pointer_shown);
                }
                match frame.kind {
                    MessageType::Ping if frame.payload.len() <= MAX_PING => {
                        tx.send(MessageType::Pong, &frame.payload)?
                    }
                    MessageType::RequestKeyframe => video.request_keyframe(),
                    MessageType::Quality => {
                        if let Ok(q) = frame.json::<QualityRequest>() {
                            video.set_quality(q.level);
                        }
                    }
                    MessageType::Pointer => {
                        if let Ok(p) = frame.json::<PointerRequest>() {
                            pointer_shown = p.shown;
                            video.set_pointer(p.shown);
                        }
                    }
                    MessageType::Input => {
                        if let Ok(e) = frame.json::<InputEvent>() {
                            desktop.input(&e, command_as_control);
                        }
                    }
                    MessageType::UnlockKey => {
                        if let (Some(u), Ok(k)) = (&unlock, frame.json::<UnlockKey>()) {
                            if self.add_unlock_key(&k, u) {
                                tx.send_json(MessageType::UnlockReady, &UnlockReady { id: k.id })?;
                            }
                        }
                    }
                    MessageType::Unlock => {
                        let reply = |outcome| tx.send_json(MessageType::UnlockResult, &UnlockResult { outcome });
                        let (Some(u), false, Ok(r)) = (&unlock, unlock_used, frame.json::<UnlockRequest>()) else {
                            reply(UnlockOutcome::Refused)?;
                            continue;
                        };
                        unlock_used = true; // a wrong one can't be tried over and over
                        let key = self.unlock_key(&r.id, &u.device_id);
                        let password = key.and_then(|k| open0_proto::unlock::open(&r.sealed, &k, &nonce, &u.host_id));
                        let Some(password) = password else {
                            reply(UnlockOutcome::UnknownKey)?;
                            continue;
                        };
                        let (desktop, tx, unlocked, name) =
                            (desktop.clone(), tx.clone(), unlocked.clone(), u.name.clone());
                        thread::spawn(move || {
                            let outcome = desktop.unlock(&password);
                            drop(password);
                            eprintln!("open0: saved password from {name}: {outcome:?}");
                            if outcome == UnlockOutcome::Unlocked {
                                unlocked.store(true, Ordering::SeqCst);
                            }
                            let _ = tx.send_json(MessageType::UnlockResult, &UnlockResult { outcome });
                        });
                    }
                    _ => {} // features this host doesn't offer
                }
            }
            Ok(())
        })();
        ended.store(true, Ordering::SeqCst);
        video.stop();
        desktop.input(&InputEvent::ReleaseAll {}, command_as_control);
        result
    }

    /// Keeps a key from a device saving this computer's password. False: not accepted.
    fn add_unlock_key(&self, k: &UnlockKey, u: &UnlockContext) -> bool {
        let mut s = self.lock();
        if !s.store.state.devices.iter().any(|d| d.id == u.device_id) {
            return false;
        }
        let Some(list) =
            crate::store::StoredUnlockKey::adding(k, &u.name, &u.device_id, &s.store.state.unlock_keys, now_secs())
        else {
            return false;
        };
        s.store.state.unlock_keys = list;
        self.save(&s);
        true
    }

    fn unlock_key(&self, id: &str, device_id: &str) -> Option<UnlockKey> {
        let s = self.lock();
        let k = s.store.state.unlock_keys.iter().find(|k| k.id == id && k.device_id == device_id)?;
        Some(UnlockKey { id: k.id.clone(), key: k.key.clone() })
    }

    /// The Mac's `runTerminal`: authOK has gone out, so attach and pass bytes both ways.
    fn terminal_loop(
        tx: &Sender,
        rx: &mut FrameReader,
        terminals: &Arc<dyn Terminals>,
        key: &str,
        size: TerminalSize,
        out: Out,
        heard: impl Fn(),
    ) -> io::Result<()> {
        // The shell has ended: the session ends after telling the client.
        let out: Out = {
            let tx = tx.clone();
            Arc::new(move |kind, payload| {
                let sent = out(kind, payload);
                if kind == MessageType::TerminalExit {
                    tx.close();
                }
                sent
            })
        };
        let shell = match terminals.attach(key, size, out) {
            Ok(shell) => shell,
            Err(e) => {
                eprintln!("open0: couldn't open a shell: {e}");
                tx.send_json(MessageType::TerminalExit, &TerminalExit { code: -1 })?;
                return Ok(());
            }
        };
        let result = (|| -> io::Result<()> {
            while let Some(frame) = rx.next_frame()? {
                heard();
                match frame.kind {
                    MessageType::Ping if frame.payload.len() <= MAX_PING => {
                        tx.send(MessageType::Pong, &frame.payload)?
                    }
                    MessageType::TerminalData => shell.write(&frame.payload),
                    MessageType::TerminalResize => {
                        if let Ok(s) = frame.json::<TerminalSize>() {
                            shell.resize(s.clamped());
                        }
                    }
                    _ => {}
                }
            }
            Ok(())
        })();
        shell.detach();
        result
    }
}

fn server_config(keys: &Keys, region_id: Option<i64>, allowed: Vec<String>) -> ServerConfig {
    ServerConfig {
        private_key: Some(keys.private_key.clone()),
        preshared_key: Some(keys.preshared_key.clone()),
        region_id,
        allowed_clients: Some(allowed),
    }
}
