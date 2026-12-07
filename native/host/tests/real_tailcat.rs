// SPDX-License-Identifier: Apache-2.0
//! Get Help end to end over real Tailcat relays: pairing on the throwaway server, a session on
//! the helper's own server, the allowlist keeping others out, and the end of access.
//! Needs a built library and the network:
//!
//!   TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-host --test real_tailcat -- --ignored

use open0_host::net::{FrameReader, Sender, Stream, Tailcat};
use open0_host::store::Store;
use open0_host::{Access, Desktop, Event, Features, Host, NoVideo, Timing, Video, VideoOut};
use open0_proto::crypto::{host_proof, random_bytes, session};
use open0_proto::pairing::PairingInvite;
use open0_proto::wire::MAX_FRAME;
use open0_proto::*;
use open0_tailcat as tc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

struct Quiet;
impl Desktop for Quiet {
    fn displays(&self) -> Vec<DisplayInfo> {
        vec![DisplayInfo { id: 1, name: "Display".into(), pixel_width: 800, pixel_height: 600 }]
    }
    fn input(&self, _: &InputEvent, _: bool) {}
    fn start_video(&self, _: VideoOut) -> Box<dyn Video> {
        Box::new(NoVideo)
    }
}

fn frames(conn: tc::Conn) -> (Sender, FrameReader, Arc<dyn Stream>) {
    let stream: Arc<dyn Stream> = Arc::new(conn);
    (Sender::new(stream.clone()), FrameReader::new(stream.clone(), MAX_FRAME), stream)
}

#[test]
#[ignore]
fn get_help_over_real_tailcat() {
    tc::load(std::env::var_os("TAILCAT_LIB").as_deref().map(std::path::Path::new)).unwrap();

    let slot: Arc<Mutex<Option<Host>>> = Arc::default();
    let host = {
        let slot = slot.clone();
        Host::new(
            Arc::new(Tailcat),
            Features::screen(Arc::new(Quiet)),
            Store::memory(),
            "Test PC".into(),
            DeviceInfo { kind: "pc".into(), model: None, os: None },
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

    // Pair, as the phone does: its own Tailcat identity, the token from the link.
    let invite = PairingInvite::parse(&host.open_pairing(Access::Help).unwrap()).unwrap();
    eprintln!("[pairing link open]");
    let device = tc::generate_keys().unwrap();
    let pairing_client =
        tc::Client::new(invite.pairing_tailcat_address.as_ref().unwrap(), Some(&device.private_key)).unwrap();
    let (tx, mut rx, _) = frames(pairing_client.dial(invite.port).unwrap());
    tx.send_json(
        MessageType::PairRequest,
        &PairRequest {
            protocol_version: 1,
            token: invite.token.clone().unwrap(),
            device_name: "Test phone".into(),
            tailcat_public_key: Some(device.public_key.clone()),
            device: None,
        },
    )
    .unwrap();
    let f = rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::PairResponse, "{:?}", String::from_utf8_lossy(&f.payload));
    eprintln!("[paired]");
    let paired: PairResponse = f.json().unwrap();
    assert_eq!(paired.one_time, Some(true));
    let address = paired.routes.tailcat_address.clone().unwrap();

    // Connect to the helper's own server and authenticate.
    let client = tc::Client::new(&address, Some(&device.private_key)).unwrap();
    let (tx, mut rx, stream) = frames(client.dial(paired.port).unwrap());
    let nonce = random_bytes(32);
    tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(paired.device_id.clone()),
            device_name: "Test phone".into(),
            probe: None,
            kind: None,
            terminal_size: None,
            find_macs: None,
            device: None,
            host_nonce: Some(nonce.clone()),
        },
    )
    .unwrap();
    eprintln!("[hello sent]");
    let challenge: Challenge = rx.next_frame().unwrap().unwrap().json().unwrap();
    let mac = session::mac(&paired.device_secret, &challenge.nonce);
    tx.send_json(MessageType::Auth, &Auth { device_id: paired.device_id.clone(), mac }).unwrap();
    eprintln!("[auth sent]");
    let f = rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::AuthOk);
    let ok: AuthOk = f.json().unwrap();
    assert!(host_proof::verify(ok.host_key.as_ref().unwrap(), ok.host_proof.as_ref().unwrap(), &nonce, &ok.host_id));
    tx.send(MessageType::Ping, br#"{"t":1}"#).unwrap();
    assert_eq!(rx.next_frame().unwrap().unwrap().kind, MessageType::Pong);
    assert!(host.snapshot().session.is_some());

    eprintln!("[pong]");
    // Someone else with the address: the allowlist keeps them out.
    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let addr = address.clone();
    std::thread::spawn(move || {
        let intruder = tc::Client::new(&addr, None).unwrap();
        let _ = done_tx.send(intruder.dial(DEFAULT_PORT).is_ok());
    });
    assert_ne!(done_rx.recv_timeout(Duration::from_secs(30)).ok(), Some(true), "a stranger got through");

    eprintln!("[intruder checked]");
    // Disconnect ends access: the session closes and the helper's server is gone.
    host.disconnect();
    eprintln!("[disconnected]");
    assert!(rx.next_frame().map(|f| f.is_none()).unwrap_or(true));
    eprintln!("[client saw the end]");
    stream.close();
    assert!(host.snapshot().helper.is_none());
    host.shut_down();
}
