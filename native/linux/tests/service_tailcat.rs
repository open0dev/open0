// SPDX-License-Identifier: Apache-2.0
//! The service over real Tailcat relays, driven through its control socket as `open0 pair` and
//! `open0 help` drive it: pair a device, switch its terminal off and on, then Get Help with a real
//! shell that ends when the CLI does. Needs a built library and the network:
//!
//!   TAILCAT_LIB=/path/to/libtailcat.so cargo test -p open0-linux --test service_tailcat -- --ignored
#![cfg(unix)]

use open0_host::net::{FrameReader, Sender, Stream, Tailcat};
use open0_host::store::Store;
use open0_host::Timing;
use open0_linux::control::{self, Conn, Reply, Request};
use open0_linux::service::{Config, Service};
use open0_proto::crypto::{random_bytes, session};
use open0_proto::pairing::PairingInvite;
use open0_proto::wire::MAX_FRAME;
use open0_proto::*;
use open0_pty::{Limits, ShellCommand, Shells};
use open0_tailcat as tc;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

struct Session {
    tx: Sender,
    rx: FrameReader,
    _client: tc::Client,
}

fn dial(address: &str, port: u16, key: &tc::Keys) -> Session {
    let client = tc::Client::new(address, Some(&key.private_key)).unwrap();
    let stream: Arc<dyn Stream> = Arc::new(client.dial(port).unwrap());
    Session { tx: Sender::new(stream.clone()), rx: FrameReader::new(stream, MAX_FRAME), _client: client }
}

fn pair_device(url: String, name: &'static str) -> std::thread::JoinHandle<(tc::Keys, PairResponse)> {
    std::thread::spawn(move || {
        let invite = PairingInvite::parse(&url).unwrap();
        let key = tc::generate_keys().unwrap();
        let mut s = dial(invite.pairing_tailcat_address.as_ref().unwrap(), invite.port, &key);
        s.tx.send_json(
            MessageType::PairRequest,
            &PairRequest {
                protocol_version: 1,
                token: invite.token.unwrap(),
                device_name: name.into(),
                tailcat_public_key: Some(key.public_key.clone()),
                device: None,
            },
        )
        .unwrap();
        let f = s.rx.next_frame().unwrap().unwrap();
        assert_eq!(f.kind, MessageType::PairResponse, "{}", String::from_utf8_lossy(&f.payload));
        (key, f.json().unwrap())
    })
}

/// hello → challenge → auth, for a terminal. `Err` holds the refusal.
fn open_terminal(key: &tc::Keys, p: &PairResponse) -> Result<Session, String> {
    let mut s = dial(p.routes.tailcat_address.as_ref().unwrap(), p.port, key);
    s.tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(p.device_id.clone()),
            device_name: "Phone".into(),
            probe: None,
            kind: Some(SessionKind::Terminal),
            terminal_size: Some(TerminalSize { cols: 80, rows: 24 }),
            find_macs: None,
            device: None,
            host_nonce: Some(random_bytes(32)),
        },
    )
    .unwrap();
    for step in 0..2 {
        let f = s.rx.next_frame().unwrap().unwrap();
        match (step, f.kind) {
            (_, MessageType::Refused) => return Err(f.json::<Refused>().unwrap().reason),
            (0, MessageType::Challenge) => {
                let c: Challenge = f.json().unwrap();
                let mac = session::mac(&p.device_secret, &c.nonce);
                s.tx.send_json(MessageType::Auth, &Auth { device_id: p.device_id.clone(), mac }).unwrap();
            }
            (1, MessageType::AuthOk) => {}
            other => panic!("unexpected {other:?}"),
        }
    }
    Ok(s)
}

fn run(s: &mut Session, command: &str, needle: &str) {
    s.tx.send(MessageType::TerminalData, format!("{command}\n").as_bytes()).unwrap();
    let mut out = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(30);
    while !String::from_utf8_lossy(&out).contains(needle) {
        assert!(Instant::now() < deadline, "no {needle:?} in {:?}", String::from_utf8_lossy(&out));
        let f = s.rx.next_frame().unwrap().expect("session closed");
        if matches!(f.kind, MessageType::TerminalData | MessageType::TerminalReplay) {
            out.extend(f.payload);
        }
    }
}

fn next(c: &mut Conn) -> Reply {
    c.recv().unwrap().expect("service closed the connection")
}

fn ask(dir: &Path, request: Request) -> Reply {
    let mut c = control::connect(Some(dir)).unwrap();
    c.send(&request).unwrap();
    next(&mut c)
}

#[test]
#[ignore]
fn service_over_real_tailcat() {
    tc::load(std::env::var_os("TAILCAT_LIB").as_deref().map(Path::new)).unwrap();
    let shells = Arc::new(Shells::new(
        ShellCommand {
            program: "/bin/sh".into(),
            args: Vec::new(),
            login: false,
            cwd: std::env::temp_dir(),
            env: vec![("PATH".into(), "/usr/bin:/bin".into()), ("TERM".into(), "xterm-256color".into())],
        },
        Limits::default(),
    ));
    let dir = std::env::temp_dir().join(format!("o0t-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let service = Service::new(Config {
        net: Arc::new(Tailcat),
        store: Store::memory(),
        desktop: None,
        terminals: shells.clone(),
        host_name: "Test box".into(),
        device: DeviceInfo { kind: "linux".into(), model: Some("Test".into()), os: None },
        timing: Timing::default(),
        user: "tester".into(),
        policy_path: dir.join("policy.json"),
        log: Arc::new(|l: &str| eprintln!("  log: {l}")),
    });
    service.start().unwrap();
    service.serve_control(control::bind(&dir).unwrap());

    // open0 pair
    let mut cli = control::connect(Some(&dir)).unwrap();
    cli.send(&Request::Pair { terminal: true }).unwrap();
    let Reply::Link { url, .. } = next(&mut cli) else { panic!("no link") };
    let phone = pair_device(url, "Test phone");
    let Reply::Prompt { name, .. } = next(&mut cli) else { panic!("no prompt") };
    cli.send(&Request::Answer { allow: true }).unwrap();
    assert_eq!(next(&mut cli), Reply::Paired { name });
    let (key, paired) = phone.join().unwrap();
    eprintln!("[paired]");

    let mut t = open_terminal(&key, &paired).unwrap();
    run(&mut t, "echo trusted-$((40+2))", "trusted-42");
    eprintln!("[terminal]");

    // open0 terminal "Test phone" off, then on.
    assert!(matches!(ask(&dir, Request::Terminal { device: "test phone".into(), on: false }), Reply::Done { .. }));
    let refused = open_terminal(&key, &paired).err().expect("refused");
    assert!(refused.starts_with("Terminal is off for this device"), "{refused}");
    assert!(matches!(ask(&dir, Request::Terminal { device: "Test phone".into(), on: true }), Reply::Done { .. }));
    let mut t = open_terminal(&key, &paired).unwrap();
    run(&mut t, "echo again-$((1+2))", "again-3");
    eprintln!("[switched]");

    // open0 help: a helper gets a shell until the CLI ends.
    let mut cli = control::connect(Some(&dir)).unwrap();
    cli.send(&Request::Help).unwrap();
    let Reply::Link { url, .. } = next(&mut cli) else { panic!("no link") };
    let helper = pair_device(url, "Helper");
    let Reply::Prompt { .. } = next(&mut cli) else { panic!("no prompt") };
    cli.send(&Request::Answer { allow: true }).unwrap();
    assert!(matches!(next(&mut cli), Reply::HelpStarted { .. }));
    let (hkey, hpaired) = helper.join().unwrap();
    assert_eq!(hpaired.one_time, Some(true));
    let mut h = open_terminal(&hkey, &hpaired).unwrap();
    assert!(matches!(next(&mut cli), Reply::SessionOpened { .. }));
    run(&mut h, "echo helping-$((2+2))", "helping-4");
    assert_eq!(shells.keys().len(), 2);
    eprintln!("[helping]");
    cli.send(&Request::EndHelp).unwrap();
    assert_eq!(next(&mut cli), Reply::HelpEnded);
    let deadline = Instant::now() + Duration::from_secs(10);
    while shells.keys().len() != 1 {
        assert!(Instant::now() < deadline, "the helper's shell is still open");
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(service.host().snapshot().helper.is_none());
    eprintln!("[help ended]");

    assert!(matches!(ask(&dir, Request::Remove { device: "Test phone".into() }), Reply::Done { .. }));
    assert!(shells.keys().is_empty());
    eprintln!("[removed]");
    service.stop();
    let _ = std::fs::remove_dir_all(&dir);
}
