// SPDX-License-Identifier: Apache-2.0
//! One session's screen video, as on Windows: a thread that captures, draws the pointer,
//! converts to NV12, encodes and sends. Sending blocks while the client is slow, and the next
//! capture is the latest picture, so a slow link gets fewer frames, never broken ones (encoded
//! frames are never dropped). A picture that hasn't changed isn't encoded again, except for a
//! keyframe the client asks for.

use super::encoder::{self, Encoder};
use super::x11::Screen;
use super::SessionEnv;
use open0_host::h264::H264Stream;
use open0_host::pixels::{self, Bgra};
use open0_host::{Video, VideoOut};
use open0_proto::QualityLevel;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Default)]
struct Control {
    stop: AtomicBool,
    keyframe: AtomicBool,
    /// The client draws the pointer itself: leave ours out of the picture.
    hide_pointer: AtomicBool,
    quality: Mutex<Option<QualityLevel>>,
}

pub struct ScreenVideo {
    control: Arc<Control>,
}

type Log = Arc<dyn Fn(&str) + Send + Sync>;

impl ScreenVideo {
    pub fn start(env: SessionEnv, out: VideoOut, log: Log) -> Self {
        let control = Arc::new(Control::default());
        let c = control.clone();
        thread::spawn(move || run(&env, &c, &out, &log));
        ScreenVideo { control }
    }
}

impl Video for ScreenVideo {
    fn request_keyframe(&self) {
        self.control.keyframe.store(true, Ordering::SeqCst);
    }
    fn set_quality(&self, level: QualityLevel) {
        *self.control.quality.lock().unwrap_or_else(|e| e.into_inner()) = Some(level);
    }
    fn set_pointer(&self, shown: bool) {
        self.control.hide_pointer.store(!shown, Ordering::SeqCst);
    }
    fn stop(&self) {
        self.control.stop.store(true, Ordering::SeqCst);
    }
}

/// How long to wait before trying again when the screen can't be captured (signed out, a
/// resolution change) or the encoder can't start.
const RETRY: Duration = Duration::from_millis(500);
/// Even a still screen is sent this often, so a client that missed something catches up.
const REFRESH: Duration = Duration::from_secs(2);

fn run(env: &SessionEnv, control: &Control, out: &VideoOut, log: &Log) {
    let started = Instant::now();
    let mut level = QualityLevel::Balanced;
    let mut stream = H264Stream::new();
    let mut nv12 = Vec::new();
    let mut composed = Vec::new();
    let mut logged = false;

    'session: while !control.stop.load(Ordering::SeqCst) {
        let mut screen = match Screen::connect(env) {
            Ok(s) => s,
            Err(e) => {
                if !logged {
                    log(&format!("Can't capture the screen yet: {e}"));
                    logged = true;
                }
                thread::sleep(RETRY);
                continue;
            }
        };
        logged = false;
        let mut encoder: Option<Encoder> = None;
        let mut last_encode = Instant::now() - Duration::from_secs(10);
        let mut last_look = last_encode;
        let mut checked_size = Instant::now();
        let mut hidden = false;

        while !control.stop.load(Ordering::SeqCst) {
            if let Some(l) = control.quality.lock().unwrap_or_else(|e| e.into_inner()).take() {
                if l != level {
                    level = l;
                    encoder = None; // remade below at the new size and rate
                }
            }
            if checked_size.elapsed() > Duration::from_secs(1) {
                checked_size = Instant::now();
                if screen.resized() {
                    continue 'session;
                }
            }
            let config = pixels::video_config(level, screen.width, screen.height);
            let interval = Duration::from_secs(1) / config.fps;
            thread::sleep(interval.saturating_sub(last_look.elapsed()));
            last_look = Instant::now();

            let changed = match screen.grab() {
                Ok(c) => c,
                Err(e) => {
                    log(&format!("Lost the screen: {e}"));
                    thread::sleep(RETRY);
                    continue 'session;
                }
            };
            let hide = control.hide_pointer.load(Ordering::SeqCst);
            let toggled = std::mem::replace(&mut hidden, hide) != hide;
            let keyframe = control.keyframe.load(Ordering::SeqCst);
            if !(changed || toggled || keyframe || encoder.is_none() || last_encode.elapsed() > REFRESH) {
                continue;
            }

            let enc = match &mut encoder {
                Some(e) => e,
                None => match encoder::load().and_then(|api| Encoder::new(api, config)) {
                    Ok(e) => encoder.insert(e),
                    Err(e) => {
                        log(&format!("Can't start the H.264 encoder: {e}"));
                        thread::sleep(Duration::from_secs(5));
                        continue;
                    }
                },
            };
            if control.keyframe.swap(false, Ordering::SeqCst) {
                enc.force_keyframe();
            }

            composed.clone_from(&screen.image);
            let stride = screen.width as usize * 4;
            if let (false, Some(shape)) = (hidden, &screen.pointer) {
                let (x, y) = screen.pointer_at;
                pixels::draw_cursor(&mut composed, screen.width, screen.height, stride, shape, x, y);
            }
            let source = Bgra { data: &composed, width: screen.width, height: screen.height, stride };
            pixels::bgra_to_nv12(&source, config.width, config.height, &mut nv12);
            last_encode = Instant::now();

            let pts = started.elapsed().as_micros() as u64;
            match enc.encode(&nv12) {
                Ok(annex_b) if annex_b.is_empty() => {}
                Ok(annex_b) => {
                    if !stream.push(&annex_b, pts, config.width, config.height, out) {
                        return; // the session is gone
                    }
                }
                Err(e) => {
                    log(&format!("Encoding failed: {e}"));
                    encoder = None;
                }
            }
        }
    }
}

/// The real pipeline on an X server: capture, pointer, NV12, OpenH264, the protocol's messages;
/// input through XTest. Ignored by default; CI runs it under Xvfb with
/// `OPEN0_OPENH264=source` and `--features openh264-source`.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop::LinuxDesktop;
    use open0_host::Desktop;
    use open0_proto::video::VideoCodec;
    use open0_proto::{InputEvent, MessageType};

    #[test]
    #[ignore]
    fn x11_screen_becomes_h264_and_takes_input() {
        let env = SessionEnv::find();
        assert!(env.display.is_some(), "needs DISPLAY");
        let desktop = LinuxDesktop::new(Arc::new(|l: &str| eprintln!("{l}")));
        assert!(desktop.available(), "the X server should be usable");
        let d = desktop.displays();
        eprintln!("displays: {d:?}");
        assert!(d[0].pixel_width > 0);

        desktop.input(&InputEvent::PointerMove { x: 0.5, y: 0.25 }, true);
        thread::sleep(Duration::from_millis(100));
        let (x, y) = crate::desktop::x11::pointer(&env).unwrap();
        let (ex, ey) = (
            ((d[0].pixel_width - 1) as f64 * 0.5).round() as i16,
            ((d[0].pixel_height - 1) as f64 * 0.25).round() as i16,
        );
        assert!((x - ex).abs() <= 1 && (y - ey).abs() <= 1, "pointer at {x},{y}, expected {ex},{ey}");

        let sent = Arc::new(Mutex::new(Vec::<(MessageType, Vec<u8>, Instant)>::new()));
        let s = sent.clone();
        let out: VideoOut = Arc::new(move |t, d| {
            s.lock().unwrap().push((t, d, Instant::now()));
            true
        });
        let video = desktop.start_video(out);
        for i in 0..20 {
            desktop.input(&InputEvent::PointerMove { x: 0.2 + i as f64 * 0.02, y: 0.5 }, true);
            thread::sleep(Duration::from_millis(50));
        }
        thread::sleep(Duration::from_secs(1));
        let asked = Instant::now();
        video.request_keyframe();
        thread::sleep(Duration::from_secs(1));
        // The pointer rests, so only leaving it out and drawing it again change the picture.
        for shown in [false, true] {
            let before = sent.lock().unwrap().len();
            video.set_pointer(shown);
            thread::sleep(Duration::from_millis(600));
            assert!(sent.lock().unwrap().len() > before, "a new picture with the pointer shown: {shown}");
        }
        video.set_quality(QualityLevel::Low);
        thread::sleep(Duration::from_secs(2));
        video.stop();
        thread::sleep(Duration::from_millis(300));

        let sent = sent.lock().unwrap();
        let formats: Vec<_> = sent.iter().filter(|m| m.0 == MessageType::VideoFormat).collect();
        let frames: Vec<_> = sent.iter().filter(|m| m.0 == MessageType::VideoFrame).collect();
        eprintln!("{} formats, {} frames", formats.len(), frames.len());
        assert_eq!(sent.first().map(|m| m.0), Some(MessageType::VideoFormat), "a format comes first");
        assert_eq!(formats[0].1[0], VideoCodec::H264 as u8);
        assert!(frames.len() >= 5, "frames: {}", frames.len());
        assert_eq!(frames[0].1[8], 1, "the first frame is a keyframe");
        assert!(frames.iter().any(|f| f.1[8] == 1 && f.2 > asked), "a keyframe after the request");
        assert!(formats.len() >= 2, "Low quality is a new size, so a new format");

        if let Ok(path) = std::env::var("OPEN0_VIDEO_DUMP") {
            let mut file = Vec::new();
            for (t, p, _) in sent.iter() {
                let (mut at, count) = match t {
                    MessageType::VideoFormat => (6, p[5] as usize),
                    MessageType::VideoFrame => (9, usize::MAX),
                    _ => continue,
                };
                let mut n = 0;
                while at + 4 <= p.len() && n < count {
                    let len = u32::from_be_bytes([p[at], p[at + 1], p[at + 2], p[at + 3]]) as usize;
                    file.extend_from_slice(&[0, 0, 0, 1]);
                    file.extend_from_slice(&p[at + 4..at + 4 + len]);
                    at += 4 + len;
                    n += 1;
                }
            }
            std::fs::write(&path, file).unwrap();
            eprintln!("wrote {path}");
        }
    }
}
