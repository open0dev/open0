// SPDX-License-Identifier: Apache-2.0
//! The service end to end over the in-memory network, with real shells: the CLI's requests on
//! the control socket, a device pairing and opening a terminal the way the apps do, the terminal
//! switch, the policy file, Get Help, removal and the audit log.
#![cfg(unix)]

use open0_host::fake::FakeNet;
use open0_host::net::{FrameReader, Sender, Stream};
use open0_host::store::Store;
use open0_host::Timing;
use open0_linux::control::{self, Conn, Reply, Request};
use open0_linux::service::{Config, Service};
use open0_proto::crypto::{random_bytes, session};
use open0_proto::pairing::PairingInvite;
use open0_proto::wire::MAX_FRAME;
use open0_proto::*;
use open0_pty::{Limits, ShellCommand, Shells};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

struct Device {
    key: String,
    paired: PairResponse,
}

struct Session {
    tx: Sender,
    rx: FrameReader,
}

fn dial(net: &FakeNet, address: &str, port: u16, key: &str) -> std::io::Result<Session> {
    let stream: Arc<dyn Stream> = net.dial(address, port, key)?;
    Ok(Session { tx: Sender::new(stream.clone()), rx: FrameReader::new(stream, MAX_FRAME) })
}

/// What the phone does with a pairing link.
fn pair_device(net: Arc<FakeNet>, url: String, key: &'static str) -> std::thread::JoinHandle<Result<Device, Refused>> {
    std::thread::spawn(move || {
        let invite = PairingInvite::parse(&url).unwrap();
        let mut s = dial(&net, invite.pairing_tailcat_address.as_ref().unwrap(), invite.port, "anyone").unwrap();
        s.tx.send_json(
            MessageType::PairRequest,
            &PairRequest {
                protocol_version: 1,
                token: invite.token.unwrap(),
                device_name: format!("Phone {key}"),
                tailcat_public_key: Some(key.into()),
                device: Some(DeviceInfo { kind: "iphone".into(), model: None, os: None }),
            },
        )
        .unwrap();
        let f = s.rx.next_frame().unwrap().unwrap();
        match f.kind {
            MessageType::PairResponse => Ok(Device { key: key.into(), paired: f.json().unwrap() }),
            _ => Err(f.json().unwrap()),
        }
    })
}

fn open_terminal(net: &FakeNet, d: &Device) -> Result<Session, Refused> {
    let address = d.paired.routes.tailcat_address.as_ref().unwrap();
    let mut s = dial(net, address, d.paired.port, &d.key).map_err(|e| Refused::new(e.to_string()))?;
    s.tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(d.paired.device_id.clone()),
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
    let f = s.rx.next_frame().unwrap().unwrap();
    if f.kind == MessageType::Refused {
        return Err(f.json().unwrap());
    }
    let challenge: Challenge = f.json().unwrap();
    let mac = session::mac(&d.paired.device_secret, &challenge.nonce);
    s.tx.send_json(MessageType::Auth, &Auth { device_id: d.paired.device_id.clone(), mac }).unwrap();
    let f = s.rx.next_frame().unwrap().unwrap();
    if f.kind == MessageType::Refused {
        return Err(f.json().unwrap());
    }
    assert_eq!(f.kind, MessageType::AuthOk);
    Ok(s)
}

/// Runs `command` in the shell and waits for `needle` in its output.
fn run(s: &mut Session, command: &str, needle: &str) {
    s.tx.send(MessageType::TerminalData, format!("{command}\n").as_bytes()).unwrap();
    let mut out = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !String::from_utf8_lossy(&out).contains(needle) {
        assert!(Instant::now() < deadline, "no {needle:?} in {:?}", String::from_utf8_lossy(&out));
        let f = s.rx.next_frame().unwrap().expect("session closed");
        if matches!(f.kind, MessageType::TerminalData | MessageType::TerminalReplay) {
            out.extend(f.payload);
        }
    }
}

fn closed(s: &mut Session) -> bool {
    (0..200).any(|_| !matches!(s.rx.next_frame(), Ok(Some(_))))
}

fn ask(dir: &Path, request: Request) -> Reply {
    let mut c = control::connect(Some(dir)).unwrap();
    c.send(&request).unwrap();
    c.recv().unwrap().unwrap()
}

fn next(c: &mut Conn) -> Reply {
    c.recv().unwrap().expect("service closed the connection")
}

fn wait_until(what: &str, f: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !f() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn temp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("o0s-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn the_cli_pairs_switches_helps_and_removes() {
    let net = Arc::new(FakeNet::default());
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
    let dir = temp("ctl");
    let policy_path = dir.join("policy.json");
    let log: Arc<Mutex<Vec<String>>> = Arc::default();
    let service = {
        let log = log.clone();
        Service::new(Config {
            net: net.clone(),
            store: Store::memory(),
            desktop: None,
            terminals: shells.clone(),
            host_name: "Test box".into(),
            device: DeviceInfo { kind: "linux".into(), model: None, os: None },
            timing: Timing { help_grace: Duration::from_millis(300), ..Timing::default() },
            user: "ann".into(),
            policy_path: policy_path.clone(),
            log: Arc::new(move |l: &str| log.lock().unwrap().push(l.to_string())),
        })
    };
    service.start().unwrap();
    let sock = dir.join("run");
    service.serve_control(control::bind(&sock).unwrap());
    let logged = |needle: &str| log.lock().unwrap().iter().any(|l| l.contains(needle));

    // `open0 pair`: the link, the device's request with its code, the answer, done.
    let mut cli = control::connect(Some(&sock)).unwrap();
    cli.send(&Request::Pair { terminal: true }).unwrap();
    let Reply::Link { url, seconds } = next(&mut cli) else { panic!("no link") };
    assert_eq!(seconds, 300);
    // Only one pairing at a time.
    assert!(matches!(ask(&sock, Request::Help), Reply::Error { .. }));
    let phone = pair_device(net.clone(), url, "nodekey:phone");
    let Reply::Prompt { name, code } = next(&mut cli) else { panic!("no prompt") };
    assert_eq!((name.as_str(), code.len()), ("Phone nodekey:phone", 4));
    cli.send(&Request::Answer { allow: true }).unwrap();
    assert_eq!(next(&mut cli), Reply::Paired { name: name.clone() });
    let phone = phone.join().unwrap().unwrap();
    assert!(logged("Phone nodekey:phone was added (may open a terminal)."));

    let Reply::Status(s) = ask(&sock, Request::Status) else { panic!() };
    assert_eq!((s.devices, s.listening, s.user.as_str(), s.auto_revoke_days), (1, true, "ann", 30));

    // A terminal with a real shell.
    let mut t = open_terminal(&net, &phone).unwrap();
    run(&mut t, "echo hi-$((6*7))", "hi-42");
    wait_until("audit", || logged("Phone nodekey:phone: terminal (connect) opened."));

    // `open0 terminal NAME off`: the session ends, and the next is refused.
    let reply = ask(&sock, Request::Terminal { device: "phone NODEKEY:phone".into(), on: false });
    assert!(matches!(reply, Reply::Done { .. }), "{reply:?}");
    assert!(closed(&mut t));
    assert!(shells.keys().is_empty());
    let refused = open_terminal(&net, &phone).err().unwrap();
    assert!(refused.reason.starts_with("Terminal is off for this device"));
    let Reply::Devices { devices } = ask(&sock, Request::Devices) else { panic!() };
    assert!(!devices[0].terminal);
    ask(&sock, Request::Terminal { device: phone.paired.device_id.clone(), on: true });
    open_terminal(&net, &phone).unwrap();

    // The policy file: Get Help off, read while running.
    std::fs::write(&policy_path, r#"{"getHelp": false, "autoRevokeDays": 7}"#).unwrap();
    wait_until("policy", || service.policy().engine.max_auto_revoke_days == Some(7));
    let Reply::Error { message } = ask(&sock, Request::Help) else { panic!("help allowed") };
    assert!(message.contains("Get Help is turned off"), "{message}");
    let Reply::Status(s) = ask(&sock, Request::Status) else { panic!() };
    assert_eq!(s.auto_revoke_days, 7);
    assert!(s.policy.contains(&"Get Help off".to_string()));
    std::fs::remove_file(&policy_path).unwrap();
    wait_until("policy gone", || service.policy().engine.help);

    // `open0 help`: a shell for the helper until the CLI goes.
    let mut cli = control::connect(Some(&sock)).unwrap();
    cli.send(&Request::Help).unwrap();
    let Reply::Link { url, .. } = next(&mut cli) else { panic!("no link") };
    let helper = pair_device(net.clone(), url, "nodekey:helper");
    let Reply::Prompt { .. } = next(&mut cli) else { panic!("no prompt") };
    cli.send(&Request::Answer { allow: true }).unwrap();
    assert!(matches!(next(&mut cli), Reply::HelpStarted { .. }));
    let helper = helper.join().unwrap().unwrap();
    assert_eq!(helper.paired.one_time, Some(true));
    let mut h = open_terminal(&net, &helper).unwrap();
    assert!(matches!(next(&mut cli), Reply::SessionOpened { .. }));
    run(&mut h, "echo helping-$((1+1))", "helping-2");
    assert_eq!(shells.keys().len(), 2);
    drop(cli); // Ctrl-C in `open0 help`
    assert!(closed(&mut h));
    wait_until("helper's shell ended", || shells.keys().len() == 1);
    wait_until("audit", || logged("Help ended for Phone nodekey:helper."));

    // A help that's declined.
    let mut cli = control::connect(Some(&sock)).unwrap();
    cli.send(&Request::Help).unwrap();
    let Reply::Link { url, .. } = next(&mut cli) else { panic!("no link") };
    let refused = pair_device(net.clone(), url, "nodekey:stranger");
    let Reply::Prompt { .. } = next(&mut cli) else { panic!("no prompt") };
    cli.send(&Request::Answer { allow: false }).unwrap();
    assert!(matches!(next(&mut cli), Reply::Declined { .. }));
    assert!(refused.join().unwrap().is_err());

    // Config, then removal by name.
    let Reply::Done { message } = ask(&sock, Request::Config { auto_revoke_days: Some(0), name: Some("Box".into()) })
    else {
        panic!()
    };
    assert!(message.contains("stay until you remove them") && message.contains("as Box"), "{message}");
    assert!(matches!(ask(&sock, Request::Remove { device: "nobody".into() }), Reply::Error { .. }));
    assert!(matches!(ask(&sock, Request::Remove { device: "Phone nodekey:phone".into() }), Reply::Done { .. }));
    assert!(shells.keys().is_empty());
    let Reply::Devices { devices } = ask(&sock, Request::Devices) else { panic!() };
    assert!(devices.is_empty());
    wait_until("audit", || logged("Phone nodekey:phone was removed."));
    service.stop();
}

#[test]
fn nobody_to_ask_means_no() {
    // A request that arrives with no `open0 pair` waiting (a link from `open0 serve` whose
    // terminal went away, say) is declined.
    let net = Arc::new(FakeNet::default());
    let service = Service::new(Config {
        net: net.clone(),
        store: Store::memory(),
        desktop: None,
        terminals: Arc::new(Shells::new(
            ShellCommand::login_shell(&open0_pty::Account::current().unwrap()),
            Limits::default(),
        )),
        host_name: "Test box".into(),
        device: DeviceInfo { kind: "linux".into(), model: None, os: None },
        timing: Timing::default(),
        user: "ann".into(),
        policy_path: temp("none").join("policy.json"),
        log: Arc::new(|_: &str| {}),
    });
    let url = service.host().open_pairing(open0_host::Access::Trusted).unwrap();
    assert!(pair_device(net, url, "nodekey:x").join().unwrap().is_err());
    assert!(service.host().snapshot().trusted.is_empty());
}
