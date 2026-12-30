// SPDX-License-Identifier: Apache-2.0
//! End-to-end tests of the engine over the in-memory network, with a client that speaks
//! the protocol the way the iPhone and Mac apps do.

use crate::engine::*;
use crate::fake::FakeNet;
use crate::net::{FrameReader, Sender, Stream};
use crate::store::Store;
use open0_proto::crypto::{host_proof, session};
use open0_proto::pairing::PairingInvite;
use open0_proto::wire::MAX_FRAME;
use open0_proto::*;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Default)]
struct FakeDesktop {
    inputs: Mutex<Vec<InputEvent>>,
    /// Nobody signed in to the desktop.
    away: std::sync::atomic::AtomicBool,
    /// Why, when it says.
    why: Mutex<Option<String>>,
    /// The lock screen, on a fake that has one; its password is "pw".
    lock: Mutex<Option<bool>>,
    starts: std::sync::atomic::AtomicUsize,
    /// What each picture was told about the pointer, with the number of the start it belongs to.
    pointer: Arc<Mutex<Vec<(usize, bool)>>>,
}

struct FakeVideo(usize, Arc<Mutex<Vec<(usize, bool)>>>);

impl Video for FakeVideo {
    fn request_keyframe(&self) {}
    fn set_quality(&self, _: QualityLevel) {}
    fn set_pointer(&self, shown: bool) {
        self.1.lock().unwrap().push((self.0, shown));
    }
    fn stop(&self) {}
}

impl Desktop for FakeDesktop {
    fn available(&self) -> bool {
        !self.away.load(std::sync::atomic::Ordering::SeqCst)
    }
    fn unavailable_reason(&self) -> Option<String> {
        self.why.lock().unwrap().clone()
    }
    fn locked(&self) -> Option<bool> {
        *self.lock.lock().unwrap()
    }
    fn unlock(&self, password: &str) -> open0_proto::unlock::UnlockOutcome {
        use open0_proto::unlock::UnlockOutcome::*;
        let mut lock = self.lock.lock().unwrap();
        match (*lock, password) {
            (Some(true), "pw") => {
                *lock = Some(false);
                Unlocked
            }
            (Some(true), _) => WrongPassword,
            (Some(false), _) => NotLocked,
            (None, _) => Refused,
        }
    }
    fn displays(&self) -> Vec<DisplayInfo> {
        vec![DisplayInfo { id: 1, name: "Display".into(), pixel_width: 1920, pixel_height: 1080 }]
    }
    fn input(&self, event: &InputEvent, _: bool) {
        self.inputs.lock().unwrap().push(event.clone());
    }
    fn start_video(&self, out: VideoOut) -> Box<dyn Video> {
        let start = self.starts.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
        let format = video::VideoFormat {
            codec: video::VideoCodec::H264,
            width: 1920,
            height: 1080,
            parameter_sets: vec![vec![0x67], vec![0x68]],
        };
        out(MessageType::VideoFormat, format.encoded());
        Box::new(FakeVideo(start, self.pointer.clone()))
    }
}

struct Rig {
    net: Arc<FakeNet>,
    desktop: Arc<FakeDesktop>,
    host: Host,
    /// Answer every pairing request with this.
    allow: Arc<Mutex<bool>>,
    /// How long the person takes to answer.
    answer_after: Arc<Mutex<Duration>>,
    prompts: Arc<Mutex<Vec<PairingPrompt>>>,
}

fn timing() -> Timing {
    Timing {
        pairing_window: Duration::from_secs(30),
        pairing_answer: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        idle: Duration::from_secs(5),
        help_grace: Duration::from_millis(300),
        help_first_connect: Duration::from_secs(5),
        pairing_linger: Duration::from_millis(100),
    }
}

fn rig() -> Rig {
    let desktop = Arc::new(FakeDesktop::default());
    rig_with(desktop.clone(), Features::screen(desktop), "pc")
}

fn rig_with(desktop: Arc<FakeDesktop>, features: Features, kind: &str) -> Rig {
    let net = Arc::new(FakeNet::default());
    let allow = Arc::new(Mutex::new(true));
    let answer_after = Arc::new(Mutex::new(Duration::ZERO));
    let prompts = Arc::new(Mutex::new(Vec::new()));
    let host_slot: Arc<Mutex<Option<Host>>> = Arc::default();
    let host = {
        let (allow, prompts, slot, after) = (allow.clone(), prompts.clone(), host_slot.clone(), answer_after.clone());
        Host::new(
            net.clone(),
            features,
            Store::memory(),
            "Test PC".into(),
            DeviceInfo { kind: kind.into(), model: None, os: None },
            timing(),
            move |e| {
                if let Event::PairingRequest(p) = e {
                    prompts.lock().unwrap().push(p.clone());
                    let (slot, allow, after) = (slot.clone(), *allow.lock().unwrap(), *after.lock().unwrap());
                    // Answer from another thread, as the UI would.
                    std::thread::spawn(move || {
                        std::thread::sleep(after);
                        let host = slot.lock().unwrap().clone().unwrap();
                        host.answer_pairing(p.id, allow);
                    });
                }
            },
        )
    };
    *host_slot.lock().unwrap() = Some(host.clone());
    Rig { net, desktop, host, allow, answer_after, prompts }
}

struct Client {
    tx: Sender,
    rx: FrameReader,
    stream: Arc<dyn Stream>,
}

impl Client {
    fn dial(net: &FakeNet, address: &str, key: &str) -> std::io::Result<Client> {
        let stream = net.dial(address, DEFAULT_PORT, key)?;
        Ok(Client { tx: Sender::new(stream.clone()), rx: FrameReader::new(stream.clone(), MAX_FRAME), stream })
    }

    fn next(&mut self) -> Option<Frame> {
        self.rx.next_frame().unwrap()
    }
}

struct Paired {
    response: PairResponse,
    key: String,
}

fn pair(r: &Rig, access: Access, key: &str) -> Result<Paired, Refused> {
    pair_with(r, access, key, true)
}

fn pair_with(r: &Rig, access: Access, key: &str, terminal: bool) -> Result<Paired, Refused> {
    let url = r.host.open_pairing_with(access, terminal).unwrap();
    let invite = PairingInvite::parse(&url).expect("link parses");
    let mut c = Client::dial(&r.net, invite.pairing_tailcat_address.as_ref().unwrap(), "anyone").unwrap();
    c.tx.send_json(
        MessageType::PairRequest,
        &PairRequest {
            protocol_version: 1,
            token: invite.token.unwrap(),
            device_name: "Ann's iPhone\n".into(),
            tailcat_public_key: Some(key.into()),
            device: Some(DeviceInfo { kind: "iphone".into(), model: Some("iPhone".into()), os: None }),
        },
    )
    .unwrap();
    let f = c.next().unwrap();
    match f.kind {
        MessageType::PairResponse => Ok(Paired { response: f.json().unwrap(), key: key.into() }),
        MessageType::Refused => Err(f.json().unwrap()),
        k => panic!("unexpected {k:?}"),
    }
}

/// Connects and authenticates like a client; returns the session client and `authOK`.
fn connect(r: &Rig, p: &Paired, secret: Option<&[u8]>) -> Result<(Client, AuthOk), Refused> {
    connect_as(r, p, secret, None, false)
}

fn connect_as(
    r: &Rig,
    p: &Paired,
    secret: Option<&[u8]>,
    kind: Option<SessionKind>,
    probe: bool,
) -> Result<(Client, AuthOk), Refused> {
    let address = p.response.routes.tailcat_address.as_ref().unwrap();
    let mut c = Client::dial(&r.net, address, &p.key).map_err(|e| Refused::new(e.to_string()))?;
    let host_nonce = open0_proto::crypto::random_bytes(32);
    c.tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(p.response.device_id.clone()),
            device_name: "Ann's iPhone".into(),
            probe: probe.then_some(true),
            kind,
            terminal_size: kind.and(Some(TerminalSize { cols: 1000, rows: 40 })),
            find_macs: None,
            device: None,
            host_nonce: Some(host_nonce.clone()),
        },
    )
    .unwrap();
    let f = c.next().unwrap();
    if f.kind == MessageType::Refused {
        return Err(f.json().unwrap());
    }
    assert_eq!(f.kind, MessageType::Challenge);
    let challenge: Challenge = f.json().unwrap();
    let mac = session::mac(secret.unwrap_or(&p.response.device_secret), &challenge.nonce);
    c.tx.send_json(MessageType::Auth, &Auth { device_id: p.response.device_id.clone(), mac }).unwrap();
    let f = c.next().unwrap();
    if f.kind == MessageType::Refused {
        return Err(f.json().unwrap());
    }
    assert_eq!(f.kind, MessageType::AuthOk);
    let ok: AuthOk = f.json().unwrap();
    // What the client checks before it sends anything else.
    assert!(host_proof::verify(
        ok.host_key.as_ref().unwrap(),
        ok.host_proof.as_ref().unwrap(),
        &host_nonce,
        &ok.host_id
    ));
    assert_eq!(ok.host_id, p.response.host_id);
    Ok((c, ok))
}

fn wait_until(what: &str, f: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !f() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn trusted_device_pairs_connects_and_controls() {
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert_eq!(p.response.one_time, None);
    assert_eq!(p.response.hosts_terminal, Some(false));
    assert_eq!(p.response.routes.tailcat_address, r.host.trusted_address());
    assert_eq!(r.prompts.lock().unwrap()[0].name, "Ann's iPhone");
    let expected_code = open0_proto::crypto::pairing_code(&[], "x"); // shape only
    assert_eq!(r.prompts.lock().unwrap()[0].code.len(), expected_code.len());

    let snap = r.host.snapshot();
    assert_eq!(snap.trusted.len(), 1);
    assert_eq!(snap.trusted[0].kind, "iphone");
    assert!(snap.pairing.is_none(), "links are single use");

    let (mut c, ok) = connect(&r, &p, None).unwrap();
    assert_eq!(ok.via, ConnectionMode::Tailcat);
    assert_eq!(ok.auto_revoke_days, Some(30));
    assert_eq!(ok.accepts_quality, Some(true));
    assert_eq!(ok.accepts_pointer, Some(true));
    assert_eq!(ok.hosts_terminal, Some(false));
    assert_eq!(ok.displays.len(), 1);
    assert_eq!(ok.device.as_ref().unwrap().kind, "pc");

    assert_eq!(c.next().unwrap().kind, MessageType::VideoFormat);
    c.tx.send(MessageType::Ping, br#"{"t":5}"#).unwrap();
    let pong = c.next().unwrap();
    assert_eq!((pong.kind, pong.payload.as_slice()), (MessageType::Pong, &br#"{"t":5}"#[..]));
    c.tx.send(MessageType::Input, br#"{"key":{"down":true,"hidUsage":4}}"#).unwrap();
    c.tx.send(MessageType::Ping, br#"{"t":6}"#).unwrap();
    c.next().unwrap();
    assert_eq!(r.desktop.inputs.lock().unwrap()[0], InputEvent::Key { hid_usage: 4, down: true });
    assert_eq!(r.host.snapshot().session.unwrap().device_name, "Ann's iPhone");
    c.tx.send(MessageType::Pointer, br#"{"shown":false}"#).unwrap();
    c.tx.send(MessageType::Pointer, br#"{"shown":true}"#).unwrap();
    c.tx.send(MessageType::Ping, br#"{"t":7}"#).unwrap();
    c.next().unwrap();
    assert_eq!(*r.desktop.pointer.lock().unwrap(), [(1, false), (1, true)]);

    c.stream.close();
    wait_until("session end", || r.host.snapshot().session.is_none());
    assert_eq!(r.desktop.inputs.lock().unwrap().last(), Some(&InputEvent::ReleaseAll {}));

    // Trusted devices stay.
    connect(&r, &p, None).unwrap();
}

#[test]
fn a_slow_answer_still_reaches_the_device() {
    // The spent link's server used to close a few seconds after the request, while the person was
    // still deciding, which dropped the answer: the iPhone said the connection closed.
    let r = rig();
    *r.answer_after.lock().unwrap() = Duration::from_millis(500);
    for access in [Access::Help, Access::Trusted] {
        let p = pair(&r, access, "nodekey:phone").unwrap();
        connect(&r, &p, None).unwrap();
    }
}

#[test]
fn renaming_the_pc_and_a_device() {
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert_eq!(p.response.host_name, "Test PC");

    r.host.rename_host("  Office PC\n");
    assert_eq!(r.host.snapshot().host_name, "Office PC");
    let (_c, ok) = connect(&r, &p, None).unwrap();
    assert_eq!(ok.host_name, "Office PC");
    let url = r.host.open_pairing(Access::Help).unwrap();
    assert_eq!(PairingInvite::parse(&url).unwrap().host_name, "Office PC");
    r.host.cancel_pairing();

    // An empty name goes back to the computer's own.
    r.host.rename_host("");
    assert_eq!(r.host.snapshot().host_name, "Test PC");
    assert_eq!(r.host.settings().host_name, None);

    let id = r.host.snapshot().trusted[0].id.clone();
    r.host.rename_device(&id, "Sam's phone");
    assert_eq!(r.host.snapshot().trusted[0].name, "Sam's phone");
    assert_eq!(r.host.snapshot().session.unwrap().device_name, "Sam's phone");
}

#[test]
fn wrong_secret_is_refused() {
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let refused = connect(&r, &p, Some(&[0u8; 32])).err().unwrap();
    assert!(refused.reason.contains("isn't paired"));
}

#[test]
fn denied_pairing_is_refused_and_keeps_nothing() {
    let r = rig();
    *r.allow.lock().unwrap() = false;
    let refused = pair(&r, Access::Trusted, "nodekey:phone").err().unwrap();
    assert!(refused.reason.contains("didn't allow"));
    assert!(r.host.snapshot().trusted.is_empty());
}

#[test]
fn a_link_works_once() {
    let r = rig();
    let url = r.host.open_pairing(Access::Trusted).unwrap();
    let invite = PairingInvite::parse(&url).unwrap();
    let address = invite.pairing_tailcat_address.clone().unwrap();
    let request = PairRequest {
        protocol_version: 1,
        token: vec![1; 24], // wrong token
        device_name: "x".into(),
        tailcat_public_key: Some("nodekey:x".into()),
        device: None,
    };
    let mut c = Client::dial(&r.net, &address, "a").unwrap();
    c.tx.send_json(MessageType::PairRequest, &request).unwrap();
    assert_eq!(c.next().unwrap().kind, MessageType::Refused);

    // A wrong token spends nothing, the right one works, a second try with it doesn't.
    let mut c = Client::dial(&r.net, &address, "a").unwrap();
    c.tx.send_json(MessageType::PairRequest, &PairRequest { token: invite.token.clone().unwrap(), ..request.clone() })
        .unwrap();
    assert_eq!(c.next().unwrap().kind, MessageType::PairResponse);
    let again = Client::dial(&r.net, &address, "a");
    if let Ok(mut c) = again {
        c.tx.send_json(MessageType::PairRequest, &PairRequest { token: invite.token.unwrap(), ..request }).unwrap();
        assert_ne!(c.next().map(|f| f.kind), Some(MessageType::PairResponse));
    }
}

#[test]
fn get_help_is_one_time() {
    let r = rig();
    let p = pair(&r, Access::Help, "nodekey:helper").unwrap();
    assert_eq!(p.response.one_time, Some(true));
    assert_ne!(p.response.routes.tailcat_address, r.host.trusted_address());
    assert!(r.host.snapshot().trusted.is_empty(), "a helper is never trusted");
    let trusted = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert_ne!(p.response.host_id, trusted.response.host_id, "each help has its own host ID");
    assert_eq!(r.host.snapshot().helper.as_deref(), Some("Ann's iPhone"));

    // Only the helper's key gets through.
    let address = p.response.routes.tailcat_address.clone().unwrap();
    assert!(r.net.dial(&address, DEFAULT_PORT, "nodekey:someone-else").is_err());

    let (c, ok) = connect(&r, &p, None).unwrap();
    assert_eq!(ok.auto_revoke_days, None);
    // authOK goes out just before the session is listed.
    wait_until("session listed", || r.host.snapshot().session.is_some());
    assert_eq!(r.host.snapshot().session.unwrap().access, Access::Help);

    // A short drop: the helper may come back within the grace time.
    c.stream.close();
    wait_until("session end", || r.host.snapshot().session.is_none());
    let (_c, _) = connect(&r, &p, None).unwrap();

    // Disconnect ends the help for good.
    r.host.disconnect();
    wait_until("help end", || r.host.snapshot().helper.is_none());
    wait_until("helper's server closed", || r.net.dial(&address, DEFAULT_PORT, &p.key).is_err());
}

#[test]
fn help_ends_after_the_grace_time() {
    let r = rig();
    let p = pair(&r, Access::Help, "nodekey:helper").unwrap();
    let (c, _) = connect(&r, &p, None).unwrap();
    c.stream.close();
    wait_until("help end", || r.host.snapshot().helper.is_none());
    assert!(connect(&r, &p, None).is_err());
}

#[test]
fn removing_a_trusted_device_locks_it_out() {
    let r = rig();
    let phone = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let mac = pair(&r, Access::Trusted, "nodekey:mac").unwrap();
    assert_eq!(phone.response.routes.tailcat_address, mac.response.routes.tailcat_address, "one stable address");
    let (mut c, _) = connect(&r, &phone, None).unwrap();
    c.next(); // video format

    r.host.remove_device(&phone.response.device_id);
    assert!(c.rx.next_frame().map(|f| f.is_none()).unwrap_or(true), "its session ends");
    assert!(connect(&r, &phone, None).is_err());
    connect(&r, &mac, None).unwrap();
}

#[test]
fn terminal_sessions_are_refused_with_no_terminal() {
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let mut c = Client::dial(&r.net, p.response.routes.tailcat_address.as_ref().unwrap(), &p.key).unwrap();
    c.tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(p.response.device_id.clone()),
            device_name: "x".into(),
            probe: None,
            kind: Some(SessionKind::Terminal),
            terminal_size: None,
            find_macs: None,
            device: None,
            host_nonce: None,
        },
    )
    .unwrap();
    let refused: Refused = c.next().unwrap().json().unwrap();
    assert_eq!(refused.no_terminal, Some(true));
}

#[test]
fn shut_down_closes_every_server() {
    let r = rig();
    pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    pair(&r, Access::Help, "nodekey:helper").unwrap();
    r.host.open_pairing(Access::Trusted).unwrap();
    r.host.shut_down();
    wait_until("servers closed", || r.net.server_count_open() == 0);
}

#[test]
fn names_from_devices_are_cleaned() {
    assert_eq!(safe_name("  Ann\u{0}'s\nPhone  "), "Ann'sPhone");
    assert_eq!(safe_name("\n"), "Device");
    assert_eq!(safe_name(&"x".repeat(100)).len(), 40);
}

// MARK: Terminals

/// Shells as a log: what was written, sizes, and which keys are open. Output is echoed back.
#[derive(Default)]
struct FakeTerminals {
    log: Arc<Mutex<Vec<String>>>,
    open: Mutex<Vec<String>>,
}

struct FakeShell {
    key: String,
    log: Arc<Mutex<Vec<String>>>,
    out: Out,
}

impl Terminals for FakeTerminals {
    fn attach(&self, key: &str, size: TerminalSize, out: Out) -> std::io::Result<Box<dyn Terminal>> {
        let mut open = self.open.lock().unwrap();
        if open.iter().any(|k| k == key) {
            out(MessageType::TerminalReplay, b"earlier".to_vec());
        } else {
            open.push(key.into());
        }
        self.log.lock().unwrap().push(format!("attach {key} {}x{}", size.cols, size.rows));
        Ok(Box::new(FakeShell { key: key.into(), log: self.log.clone(), out }))
    }
    fn end(&self, key: &str) {
        self.open.lock().unwrap().retain(|k| k != key);
        self.log.lock().unwrap().push(format!("end {key}"));
    }
    fn end_all(&self) {
        self.open.lock().unwrap().clear();
        self.log.lock().unwrap().push("end all".into());
    }
}

impl Terminal for FakeShell {
    fn write(&self, data: &[u8]) {
        (self.out)(MessageType::TerminalData, data.to_vec());
    }
    fn resize(&self, size: TerminalSize) {
        self.log.lock().unwrap().push(format!("resize {}x{}", size.cols, size.rows));
    }
    fn detach(&self) {
        self.log.lock().unwrap().push(format!("detach {}", self.key));
    }
}

fn server_rig() -> (Rig, Arc<FakeTerminals>) {
    let terminals = Arc::new(FakeTerminals::default());
    let r = rig_with(Arc::default(), Features::terminal(terminals.clone()), "linux");
    (r, terminals)
}

fn logged(t: &FakeTerminals) -> Vec<String> {
    t.log.lock().unwrap().clone()
}

#[test]
fn a_server_offers_a_terminal_and_refuses_the_screen() {
    let (r, terminals) = server_rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert_eq!(p.response.hosts_terminal, Some(true));
    assert_eq!(p.response.hosts_screen, Some(false));

    // Screen (and clients that don't say, which mean screen) are refused in plain words.
    let refused = connect(&r, &p, None).err().expect("refused");
    assert_eq!(refused.reason, "This computer doesn't share its screen yet. Use Terminal.");
    assert_eq!(refused.no_terminal, None);

    // A probe gets in, and hears what this computer offers.
    let (_, ok) = connect_as(&r, &p, None, None, true).unwrap();
    assert_eq!(ok.kind, Some(SessionKind::Terminal));
    assert_eq!(ok.hosts_screen, Some(false));

    let (mut c, ok) = connect_as(&r, &p, None, Some(SessionKind::Terminal), false).unwrap();
    assert_eq!(ok.kind, Some(SessionKind::Terminal));
    assert_eq!(ok.hosts_terminal, Some(true));
    assert!(ok.displays.is_empty() && ok.accepts_quality.is_none() && ok.accepts_pointer.is_none());
    let key = terminal_key(&p.response.device_id);
    // The size the client asked for, clamped.
    wait_until("attach", || logged(&terminals).contains(&format!("attach {key} 500x40")));

    c.tx.send(MessageType::TerminalData, b"ls\r").unwrap();
    let f = c.next().unwrap();
    assert_eq!((f.kind, f.payload.as_slice()), (MessageType::TerminalData, &b"ls\r"[..]));
    c.tx.send_json(MessageType::TerminalResize, &TerminalSize { cols: 1, rows: 30 }).unwrap();
    wait_until("resize", || logged(&terminals).contains(&"resize 10x30".to_string()));
    assert_eq!(r.host.snapshot().session.map(|s| s.kind), Some(SessionKind::Terminal));

    // Dropping the session leaves the shell; coming back re-attaches with what it missed.
    c.stream.close();
    wait_until("detach", || logged(&terminals).contains(&format!("detach {key}")));
    assert!(!logged(&terminals).iter().any(|l| l.starts_with("end")));
    let (mut c, _) = connect_as(&r, &p, None, Some(SessionKind::Terminal), false).unwrap();
    let f = c.next().unwrap();
    assert_eq!((f.kind, f.payload.as_slice()), (MessageType::TerminalReplay, &b"earlier"[..]));

    // Removing the device ends its shell.
    r.host.remove_device(&p.response.device_id);
    wait_until("shell ended", || logged(&terminals).contains(&format!("end {key}")));
    assert_eq!(c.rx.next_frame().ok().flatten().map(|f| f.kind), None);
}

#[test]
fn a_new_terminal_session_replaces_the_old_one_for_that_device_only() {
    let (r, _) = server_rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let q = pair(&r, Access::Trusted, "nodekey:mac").unwrap();
    let (mut first, _) = connect_as(&r, &p, None, Some(SessionKind::Terminal), false).unwrap();
    let (_other, _) = connect_as(&r, &q, None, Some(SessionKind::Terminal), false).unwrap();
    wait_until("two sessions", || r.host.snapshot().sessions.len() == 2);
    let (_second, _) = connect_as(&r, &p, None, Some(SessionKind::Terminal), false).unwrap();
    assert_eq!(first.rx.next_frame().ok().flatten().map(|f| f.kind), None, "older session closed");
    wait_until("still two sessions", || r.host.snapshot().sessions.len() == 2);
}

#[test]
fn the_helpers_shell_ends_with_the_help() {
    let (r, terminals) = server_rig();
    let p = pair(&r, Access::Help, "nodekey:helper").unwrap();
    assert_eq!(p.response.one_time, Some(true));
    let (_c, _) = connect_as(&r, &p, None, Some(SessionKind::Terminal), false).unwrap();
    r.host.end_help();
    let key = terminal_key(&p.response.device_id);
    wait_until("shell ended", || logged(&terminals).contains(&format!("end {key}")));
}

#[test]
fn a_pc_with_a_screen_says_pc() {
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert_eq!(p.response.hosts_screen, None);
    let refused = connect_as(&r, &p, None, Some(SessionKind::Terminal), false).err().expect("refused");
    assert_eq!(refused.reason, "This PC doesn't offer a terminal.");
    assert_eq!(refused.no_terminal, Some(true));
}

// MARK: Policy and the terminal switch

fn terminal(r: &Rig, p: &Paired) -> Result<(Client, AuthOk), Refused> {
    connect_as(r, p, None, Some(SessionKind::Terminal), false)
}

#[test]
fn a_device_with_its_terminal_off_is_refused_and_its_shell_ends() {
    let (r, terminals) = server_rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert!(r.host.snapshot().trusted[0].terminal, "on by default");
    let (mut c, _) = terminal(&r, &p).unwrap();
    let key = terminal_key(&p.response.device_id);
    wait_until("attach", || logged(&terminals).iter().any(|l| l.starts_with(&format!("attach {key}"))));

    r.host.set_device_terminal(&p.response.device_id, false);
    wait_until("shell ended", || logged(&terminals).contains(&format!("end {key}")));
    assert_eq!(c.rx.next_frame().ok().flatten().map(|f| f.kind), None, "session closed");
    assert!(!r.host.snapshot().trusted[0].terminal);
    let refused = terminal(&r, &p).err().expect("refused");
    assert_eq!(refused.reason, "Terminal is off for this device. Turn it on on the computer.");
    // A probe still checks the way in.
    connect_as(&r, &p, None, None, true).unwrap();

    r.host.set_device_terminal(&p.response.device_id, true);
    terminal(&r, &p).unwrap();
}

#[test]
fn a_device_can_be_paired_without_a_terminal() {
    let (r, _) = server_rig();
    let p = pair_with(&r, Access::Trusted, "nodekey:phone", false).unwrap();
    assert!(!r.host.snapshot().trusted[0].terminal);
    assert!(terminal(&r, &p).is_err());
    // A helper always gets one: it's what Get Help is for here.
    let h = pair_with(&r, Access::Help, "nodekey:helper", false).unwrap();
    terminal(&r, &h).unwrap();
}

#[test]
fn the_policy_turns_terminals_and_help_off() {
    let (r, terminals) = server_rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let h = pair(&r, Access::Help, "nodekey:helper").unwrap();
    let (mut c, _) = terminal(&r, &p).unwrap();
    let (_hc, _) = terminal(&r, &h).unwrap();
    wait_until("two sessions", || r.host.snapshot().sessions.len() == 2);

    r.host.set_policy(Policy { terminal: false, ..Policy::default() });
    wait_until("shells ended", || logged(&terminals).contains(&"end all".to_string()));
    assert_eq!(c.rx.next_frame().ok().flatten().map(|f| f.kind), None, "session closed");
    let refused = terminal(&r, &p).err().expect("refused");
    assert_eq!(refused.reason, "Terminal is turned off on this computer by its administrator.");

    r.host.set_policy(Policy { help: false, ..Policy::default() });
    wait_until("help ended", || r.host.snapshot().helper.is_none());
    let e = r.host.open_pairing(Access::Help).expect_err("no help");
    assert_eq!(e.to_string(), "Get Help is turned off on this computer by its administrator.");
    // Connect still works, and terminals are back.
    r.host.open_pairing(Access::Trusted).unwrap();
    terminal(&r, &p).unwrap();
}

#[test]
fn the_policy_caps_auto_revoke() {
    let p = Policy { max_auto_revoke_days: Some(7), ..Policy::default() };
    assert_eq!((p.auto_revoke_days(30), p.auto_revoke_days(3), p.auto_revoke_days(0)), (7, 3, 7));
    assert_eq!(Policy::default().auto_revoke_days(0), 0);

    let (r, _) = server_rig();
    let d = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    r.host.set_policy(p);
    let (_, ok) = terminal(&r, &d).unwrap();
    assert_eq!(ok.auto_revoke_days, Some(7));
}

#[test]
fn a_desktop_nobody_is_signed_in_to_is_refused_until_someone_is() {
    let desktop = Arc::new(FakeDesktop::default());
    let terminals = Arc::new(FakeTerminals::default());
    desktop.away.store(true, std::sync::atomic::Ordering::SeqCst);
    let features = Features { desktop: Some(desktop.clone()), terminals: Some(terminals) };
    let r = rig_with(Arc::default(), features, "linux");
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    assert_eq!(p.response.hosts_screen, Some(false), "no screen while nobody is signed in");
    let refused = connect(&r, &p, None).err().expect("refused");
    assert_eq!(refused.reason, "Nobody is signed in to this computer's desktop. Use Terminal.");
    *desktop.why.lock().unwrap() = Some("At the computer, run: open0 allow-screen".into());
    let refused = connect(&r, &p, None).err().expect("refused");
    assert_eq!(refused.reason, "At the computer, run: open0 allow-screen", "the desktop's own reason");
    *desktop.why.lock().unwrap() = None;

    desktop.away.store(false, std::sync::atomic::Ordering::SeqCst);
    let (_, ok) = connect(&r, &p, None).unwrap();
    assert_eq!(ok.hosts_screen, None);
    assert_eq!(ok.displays.len(), 1);
}

#[test]
fn an_approve_session_is_refused_with_its_code() {
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let refused = connect_as(&r, &p, None, Some(SessionKind::Approve), false).err().expect("refused");
    assert_eq!(refused.code.as_deref(), Some("notAsked"));
}

/// The next frame of one of these kinds, skipping video and the rest.
fn next_of(c: &mut Client, kinds: &[MessageType]) -> Frame {
    loop {
        let f = c.next().expect("a frame");
        if kinds.contains(&f.kind) {
            return f;
        }
    }
}

#[test]
fn a_saved_password_unlocks_once_per_session() {
    use open0_proto::unlock::*;
    let r = rig();
    let p = pair(&r, Access::Trusted, "nodekey:phone").unwrap();
    let (_, ok) = connect(&r, &p, None).unwrap();
    assert_eq!(ok.accepts_unlock, None, "no lock screen, no unlock");

    *r.desktop.lock.lock().unwrap() = Some(true);
    let (mut c, ok) = connect(&r, &p, None).unwrap();
    assert_eq!(ok.accepts_unlock, Some(true));
    let state: LockState = next_of(&mut c, &[MessageType::LockState]).json().unwrap();
    assert!(state.locked && state.nonce.len() == 32);

    let key = UnlockKey { id: "6F9619FF-8B86-D011-B42D-00C04FC964FF".into(), key: vec![9; 32] };
    c.tx.send_json(MessageType::UnlockKey, &key).unwrap();
    let ready: UnlockReady = next_of(&mut c, &[MessageType::UnlockReady]).json().unwrap();
    assert_eq!(ready.id, key.id);
    let other = UnlockKey { key: vec![1; 32], ..key.clone() };
    c.tx.send_json(MessageType::UnlockKey, &other).unwrap();

    let starts = r.desktop.starts.load(std::sync::atomic::Ordering::SeqCst);
    c.tx.send_json(MessageType::Pointer, &PointerRequest { shown: false }).unwrap();
    let sealed = seal("pw", &key, &state.nonce, &ok.host_id).unwrap();
    c.tx.send_json(MessageType::Unlock, &UnlockRequest { id: key.id.clone(), sealed: sealed.clone() }).unwrap();
    let result: UnlockResult = next_of(&mut c, &[MessageType::UnlockResult, MessageType::UnlockReady]).json().unwrap();
    assert_eq!(result.outcome, UnlockOutcome::Unlocked, "the second key for the same id wasn't taken");
    let state: LockState = next_of(&mut c, &[MessageType::LockState]).json().unwrap();
    assert!(!state.locked);

    c.tx.send_json(MessageType::Unlock, &UnlockRequest { id: key.id.clone(), sealed }).unwrap();
    let again: UnlockResult = next_of(&mut c, &[MessageType::UnlockResult]).json().unwrap();
    assert_eq!(again.outcome, UnlockOutcome::Refused, "once per session");
    c.tx.send_json(MessageType::Ping, &serde_json::json!({"t": 1})).unwrap();
    next_of(&mut c, &[MessageType::Pong]);
    assert!(
        r.desktop.starts.load(std::sync::atomic::Ordering::SeqCst) > starts,
        "the picture restarts after unlocking"
    );
    let told = r.desktop.pointer.lock().unwrap().clone();
    assert_eq!(told, [(starts, false), (starts + 1, false)], "and still leaves the pointer out");

    // A key is the device's own, and goes with it.
    *r.desktop.lock.lock().unwrap() = Some(true);
    let (mut c, ok) = connect(&r, &p, None).unwrap();
    let state: LockState = next_of(&mut c, &[MessageType::LockState]).json().unwrap();
    let wrong = seal("nope", &key, &state.nonce, &ok.host_id).unwrap();
    c.tx.send_json(MessageType::Unlock, &UnlockRequest { id: key.id.clone(), sealed: wrong }).unwrap();
    let result: UnlockResult = next_of(&mut c, &[MessageType::UnlockResult]).json().unwrap();
    assert_eq!(result.outcome, UnlockOutcome::WrongPassword);
    drop(c);
    r.host.remove_device(&p.response.device_id);
    assert_eq!(r.host.unlock_key_count(), 0, "removed with its device");
}
