// SPDX-License-Identifier: Apache-2.0
//! The screen end to end over real Tailcat relays, on a real X server: pair as a phone does,
//! open a Screen session, get H.264 video, move the pointer. Needs a built library, the
//! network, an X server and OpenH264:
//!
//!   Xvfb :77 -noreset -screen 0 1920x1080x24 &
//!   DISPLAY=:77 OPEN0_OPENH264=source TAILCAT_LIB=/path/to/libtailcat.so \
//!     cargo test -p open0-linux --features openh264-source --test screen_tailcat -- --ignored
#![cfg(target_os = "linux")]

use open0_host::net::{FrameReader, Sender, Stream, Tailcat};
use open0_host::store::Store;
use open0_host::{Access, Event, Features, Host, Timing};
use open0_linux::desktop::{x11, LinuxDesktop, SessionEnv};
use open0_proto::crypto::{random_bytes, session};
use open0_proto::pairing::PairingInvite;
use open0_proto::wire::MAX_FRAME;
use open0_proto::*;
use open0_tailcat as tc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[test]
#[ignore]
fn screen_over_real_tailcat() {
    tc::load(std::env::var_os("TAILCAT_LIB").as_deref().map(std::path::Path::new)).unwrap();
    let desktop = Arc::new(LinuxDesktop::new(Arc::new(|l: &str| eprintln!("{l}"))));
    let slot: Arc<Mutex<Option<Host>>> = Arc::default();
    let host = {
        let slot = slot.clone();
        Host::new(
            Arc::new(Tailcat),
            Features { desktop: Some(desktop), terminals: None },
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

    let invite = PairingInvite::parse(&host.open_pairing(Access::Trusted).unwrap()).unwrap();
    let key = tc::generate_keys().unwrap();
    let dial = |address: &str| {
        let client = tc::Client::new(address, Some(&key.private_key)).unwrap();
        let stream: Arc<dyn Stream> = Arc::new(client.dial(invite.port).unwrap());
        (Sender::new(stream.clone()), FrameReader::new(stream, MAX_FRAME), client)
    };
    let (tx, mut rx, _c) = dial(invite.pairing_tailcat_address.as_ref().unwrap());
    tx.send_json(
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
    let f = rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::PairResponse, "{}", String::from_utf8_lossy(&f.payload));
    let paired: PairResponse = f.json().unwrap();
    assert_eq!(paired.hosts_screen, None, "a screen is offered");

    let (tx, mut rx, _c2) = dial(paired.routes.tailcat_address.as_ref().unwrap());
    tx.send_json(
        MessageType::Hello,
        &Hello {
            protocol_version: 1,
            device_id: Some(paired.device_id.clone()),
            device_name: "Test phone".into(),
            probe: None,
            kind: Some(SessionKind::Screen),
            terminal_size: None,
            find_macs: None,
            device: None,
            host_nonce: Some(random_bytes(32)),
        },
    )
    .unwrap();
    let challenge: Challenge = rx.next_frame().unwrap().unwrap().json().unwrap();
    let mac = session::mac(&paired.device_secret, &challenge.nonce);
    tx.send_json(MessageType::Auth, &Auth { device_id: paired.device_id.clone(), mac }).unwrap();
    let f = rx.next_frame().unwrap().unwrap();
    assert_eq!(f.kind, MessageType::AuthOk, "{}", String::from_utf8_lossy(&f.payload));
    let ok: AuthOk = f.json().unwrap();
    assert_eq!(ok.displays.len(), 1);
    eprintln!("displays: {:?}", ok.displays);

    let (mut formats, mut frames) = (0, 0);
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut moved = false;
    while frames < 3 {
        assert!(Instant::now() < deadline, "{formats} formats, {frames} frames");
        let f = rx.next_frame().unwrap().expect("session closed early");
        match f.kind {
            MessageType::VideoFormat => formats += 1,
            MessageType::VideoFrame => {
                frames += 1;
                if !moved {
                    moved = true;
                    tx.send_json(MessageType::Input, &InputEvent::PointerMove { x: 0.75, y: 0.5 }).unwrap();
                }
            }
            _ => {}
        }
    }
    assert!(formats >= 1);
    std::thread::sleep(Duration::from_millis(300));
    let (x, y) = x11::pointer(&SessionEnv::find()).unwrap();
    let w = ok.displays[0].pixel_width as f64;
    let h = ok.displays[0].pixel_height as f64;
    assert!(
        ((x as f64) - (w - 1.0) * 0.75).abs() <= 1.0 && ((y as f64) - (h - 1.0) * 0.5).abs() <= 1.0,
        "pointer at {x},{y}"
    );
    host.shut_down();
}
