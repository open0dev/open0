// SPDX-License-Identifier: Apache-2.0
//! Runs the engine with real Tailcat on any OS, with no screen or input: for trying pairing
//! and sessions from the Open0 apps before the Windows app can.
//!
//!   cargo run -p open0-host --example serve -- /path/to/libtailcat.(dylib|so|dll) [help|connect] [--yes]
//!
//! It prints a pairing link (secret: anyone with it can ask to pair), asks before allowing a
//! device (`--yes` allows the first one without asking, for scripted tests), and logs the input
//! it receives. State is kept in memory only. `OPEN0_DEBUG=1` also logs each accepted connection.
//!
//! To try it from the iOS Simulator, build the app signed (ad hoc is enough): an unsigned build
//! can't use the Keychain, so it dials with a new Tailcat key each time and the host's allowlist
//! never lets the session in.

use open0_host::engine::Snapshot;
use open0_host::{
    net::Tailcat, store::Store, Access, Desktop, Event, Features, Host, NoVideo, Timing, Video, VideoOut,
};
use open0_proto::{DeviceInfo, DisplayInfo, InputEvent};
use std::io::BufRead;
use std::sync::{mpsc, Arc};

struct LogDesktop;

impl Desktop for LogDesktop {
    fn displays(&self) -> Vec<DisplayInfo> {
        vec![DisplayInfo { id: 1, name: "Display".into(), pixel_width: 1920, pixel_height: 1080 }]
    }
    fn input(&self, event: &InputEvent, _: bool) {
        println!("input: {event:?}");
    }
    fn start_video(&self, _: VideoOut) -> Box<dyn Video> {
        Box::new(NoVideo)
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let lib = args.first().expect("usage: serve <libtailcat path> [help|connect] [--yes]");
    let access = if args.iter().any(|a| a == "connect") { Access::Trusted } else { Access::Help };
    let mut auto_allow = args.iter().any(|a| a == "--yes");
    open0_tailcat::load(Some(lib.as_ref())).expect("load libtailcat");

    let (tx, rx) = mpsc::channel();
    let host = Host::new(
        Arc::new(Tailcat),
        Features::screen(Arc::new(LogDesktop)),
        Store::memory(),
        "Open0 test host".into(),
        DeviceInfo { kind: "pc".into(), model: Some("Windows PC".into()), os: Some("Windows 11".into()) },
        Timing::default(),
        move |e| {
            let _ = tx.send(e);
        },
    );
    let url = host.open_pairing(access).expect("open pairing");
    println!("Pairing link ({access:?}), valid 5 minutes:\n{url}\n");

    let stdin = std::io::stdin();
    let mut last: Option<Snapshot> = None;
    for e in rx {
        match e {
            Event::PairingRequest(p) => {
                if auto_allow {
                    println!("{} wants to connect. Code {}. Allowed (--yes)", p.name, p.code);
                    auto_allow = false; // the link is single-use anyway
                    host.answer_pairing(p.id, true);
                    continue;
                }
                println!("{} wants to connect. Code {}. Allow? [y/N]", p.name, p.code);
                let mut line = String::new();
                let _ = stdin.lock().read_line(&mut line);
                host.answer_pairing(p.id, line.trim().eq_ignore_ascii_case("y"));
            }
            Event::Changed => {
                let s = host.snapshot();
                if last.as_ref().map(|l| (&l.session, &l.helper)) != Some((&s.session, &s.helper)) {
                    println!("session: {:?}, helper: {:?}", s.session, s.helper);
                }
                last = Some(s);
            }
            Event::Error(text) => eprintln!("error: {text}"),
        }
    }
}
