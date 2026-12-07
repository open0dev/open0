// SPDX-License-Identifier: Apache-2.0
//! A terminal end to end over real Tailcat relays, with a real shell: pair as a phone does,
//! open a terminal, run a command, drop and come back to the same shell, then remove the
//! device and see its shell end. Needs a built library and the network:
//!
//!   TAILCAT_LIB=/path/to/libtailcat.so cargo test -p open0-linux --test terminal_tailcat -- --ignored
#![cfg(unix)]

use open0_host::net::{FrameReader, Sender, Stream, Tailcat};
use open0_host::store::Store;
use open0_host::{Access, Event, Features, Host, Timing};
use open0_proto::crypto::{random_bytes, session};
use open0_proto::pairing::PairingInvite;
use open0_proto::wire::MAX_FRAME;
use open0_proto::*;
use open0_pty::{Limits, ShellCommand, Shells};
use open0_tailcat as tc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

struct Conn {
    tx: Sender,
    rx: FrameReader,
    stream: Arc<dyn Stream>,
    /// Dropping the client closes its connections.
    _client: tc::Client,
}

fn dial(address: &str, port: u16, key: &tc::Keys) -> Conn {
    let client = tc::Client::new(address, Some(&key.private_key)).unwrap();
    let stream: Arc<dyn Stream> = Arc::new(client.dial(port).unwrap());
    Conn { tx: Sender::new(stream.clone()), rx: FrameReader::new(stream.clone(), MAX_FRAME), stream, _client: client }
}

/// hello → challenge → auth → authOK for a terminal.
fn open_terminal(address: &str, port: u16, key: &tc::Keys, paired: &PairResponse) -> (Conn, AuthOk) {
    let mut c = dial(address, port, key);
    c.tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(paired.device_id.clone()),
            device_name: "Test phone".into(),
            probe: None,
            kind: Some(SessionKind::Terminal),
            terminal_size: Some(TerminalSize { cols: 90, rows: 30 }),
            find_macs: None,
            device: None,
            host_nonce: Some(random_bytes(32)),
        },
    )
    .unwrap();
    let f = c.rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::Challenge, "{}", String::from_utf8_lossy(&f.payload));
    let challenge: Challenge = f.json().unwrap();
    let mac = session::mac(&paired.device_secret, &challenge.nonce);
    c.tx.send_json(MessageType::Auth, &Auth { device_id: paired.device_id.clone(), mac }).unwrap();
    let f = c.rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::AuthOk, "{}", String::from_utf8_lossy(&f.payload));
    (c, f.json().unwrap())
}

/// Reads frames until the terminal output contains `needle`. Returns (replay, data) text.
fn read_until(c: &mut Conn, needle: &str) -> (String, String) {
    let (mut replay, mut data) = (Vec::new(), Vec::new());
    let deadline = Instant::now() + Duration::from_secs(30);
    while !String::from_utf8_lossy(&data).contains(needle) {
        assert!(Instant::now() < deadline, "no {needle:?} in {:?}", String::from_utf8_lossy(&data));
        let f = c.rx.next_frame().unwrap().expect("session closed early");
        match f.kind {
            MessageType::TerminalReplay => replay.extend(f.payload),
            MessageType::TerminalData => data.extend(f.payload),
            _ => {}
        }
    }
    (String::from_utf8_lossy(&replay).into_owned(), String::from_utf8_lossy(&data).into_owned())
}

#[test]
#[ignore]
fn terminal_over_real_tailcat() {
    tc::load(std::env::var_os("TAILCAT_LIB").as_deref().map(std::path::Path::new)).unwrap();
    let command = ShellCommand {
        program: "/bin/sh".into(),
        args: Vec::new(),
        login: false,
        cwd: std::env::temp_dir(),
        env: vec![("PATH".into(), "/usr/bin:/bin".into()), ("TERM".into(), "xterm-256color".into())],
    };
    let shells = Arc::new(Shells::new(command, Limits::default()));
    let slot: Arc<Mutex<Option<Host>>> = Arc::default();
    let host = {
        let slot = slot.clone();
        Host::new(
            Arc::new(Tailcat),
            Features::terminal(shells.clone()),
            Store::memory(),
            "Test box".into(),
            DeviceInfo { kind: "linux".into(), model: Some("Test".into()), os: None },
            Timing::default(),
            move |e| {
                if let Event::PairingRequest(p) = e {
                    let slot = slot.clone();
                    std::thread::spawn(move || slot.lock().unwrap().clone().unwrap().answer_pairing(p.id, true));
                }
            },
        )
    };
    *slot.lock().unwrap() = Some(host.clone());

    // Pair for Connect.
    let invite = PairingInvite::parse(&host.open_pairing(Access::Trusted).unwrap()).unwrap();
    let key = tc::generate_keys().unwrap();
    let mut p = dial(invite.pairing_tailcat_address.as_ref().unwrap(), invite.port, &key);
    p.tx.send_json(
        MessageType::PairRequest,
        &PairRequest {
            protocol_version: 1,
            token: invite.token.clone().unwrap(),
            device_name: "Test phone".into(),
            tailcat_public_key: Some(key.public_key.clone()),
            device: None,
        },
    )
    .unwrap();
    let f = p.rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::PairResponse, "{}", String::from_utf8_lossy(&f.payload));
    let paired: PairResponse = f.json().unwrap();
    assert_eq!((paired.hosts_terminal, paired.hosts_screen), (Some(true), Some(false)));
    let address = paired.routes.tailcat_address.clone().unwrap();
    eprintln!("[paired]");

    // A terminal: a command runs in a real shell.
    let (mut c, ok) = open_terminal(&address, paired.port, &key, &paired);
    assert_eq!(ok.kind, Some(SessionKind::Terminal));
    c.tx.send(MessageType::TerminalData, b"stty size; echo marker-$((40+2))\n").unwrap();
    let (_, out) = read_until(&mut c, "marker-42");
    assert!(out.contains("30 90"), "{out}");
    eprintln!("[command ran]");

    // Drop the connection while something prints, come back: same shell, missed output replayed.
    c.tx.send(MessageType::TerminalData, b"sleep 2; echo while-away-$((1+1))\n").unwrap();
    std::thread::sleep(Duration::from_millis(300));
    c.stream.close();
    std::thread::sleep(Duration::from_secs(4));
    let (mut c, _) = open_terminal(&address, paired.port, &key, &paired);
    c.tx.send(MessageType::TerminalData, b"echo back-$((2+2))\n").unwrap();
    let (replay, out) = read_until(&mut c, "back-4");
    assert!(replay.contains("while-away-2"), "replay: {replay:?}");
    assert!(replay.contains("marker-42"), "replay: {replay:?}");
    assert!(out.contains("back-4"));
    assert_eq!(shells.keys().len(), 1);
    eprintln!("[re-attached]");

    // `exit` ends the shell: terminalExit with its code, then the session closes.
    c.tx.send(MessageType::TerminalData, b"exit 7\n").unwrap();
    let code = loop {
        let f = c.rx.next_frame().unwrap().expect("closed before terminalExit");
        if f.kind == MessageType::TerminalExit {
            break f.json::<TerminalExit>().unwrap().code;
        }
    };
    assert_eq!(code, 7);
    assert!(c.rx.next_frame().map(|f| f.is_none()).unwrap_or(true), "session stays open after exit");
    eprintln!("[exit seen]");

    // A new shell, then removing the device ends it.
    let (mut c, _) = open_terminal(&address, paired.port, &key, &paired);
    c.tx.send(MessageType::TerminalData, b"echo fresh-$((3+3))\n").unwrap();
    read_until(&mut c, "fresh-6");
    host.remove_device(&paired.device_id);
    assert!(shells.keys().is_empty());
    // Output already on its way may arrive first; then the session closes.
    let closed = (0..100).any(|_| !matches!(c.rx.next_frame(), Ok(Some(_))));
    assert!(closed, "the removed device's session stayed open");
    eprintln!("[removed]");
    host.shut_down();
}
