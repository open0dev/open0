// SPDX-License-Identifier: Apache-2.0
//! One session's screen video: a thread that captures, draws the pointer, converts to NV12,
//! encodes and sends. Sending blocks while the client is slow; meanwhile Desktop Duplication
//! keeps only the latest picture, so a slow link gets fewer frames, never broken ones (encoded
//! frames are never dropped). A picture that hasn't changed isn't encoded again, except for a
//! keyframe the client asks for.

use crate::capture::{Capture, Update};
use crate::encoder::{self, Encoder};
use open0_host::h264::H264Stream;
use open0_host::pixels::{self, Bgra};
use open0_host::{Video, VideoOut};
use open0_proto::QualityLevel;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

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

impl ScreenVideo {
    pub fn start(out: VideoOut) -> Self {
        let control = Arc::new(Control::default());
        let c = control.clone();
        thread::spawn(move || {
            unsafe {
                let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            }
            run(&c, &out);
            unsafe { CoUninitialize() };
        });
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

/// How long to wait before trying again when the desktop can't be captured (a UAC prompt, the
/// lock screen) or the encoder can't start.
const RETRY: Duration = Duration::from_millis(500);

fn run(control: &Control, out: &VideoOut) {
    if let Err(e) = encoder::startup() {
        eprintln!("open0: Media Foundation unavailable: {e}");
        return;
    }
    let started = Instant::now();
    let mut level = QualityLevel::Balanced;
    let mut stream = H264Stream::new();
    let mut nv12 = Vec::new();
    let mut composed = Vec::new();
    let mut logged = false;

    'session: while !control.stop.load(Ordering::SeqCst) {
        let mut capture = match Capture::new() {
            Ok(c) => c,
            Err(e) => {
                if !logged {
                    eprintln!("open0: can't capture the screen yet: {e}");
                    logged = true;
                }
                thread::sleep(RETRY);
                continue;
            }
        };
        logged = false;
        let mut encoder: Option<Encoder> = None;
        let mut dirty = true;
        let mut hidden = false;
        let mut last_encode = Instant::now() - Duration::from_secs(1);

        while !control.stop.load(Ordering::SeqCst) {
            if let Some(l) = control.quality.lock().unwrap_or_else(|e| e.into_inner()).take() {
                if l != level {
                    level = l;
                    encoder = None; // remade below at the new size and rate
                }
            }
            let config = pixels::video_config(level, capture.width, capture.height);
            let interval = Duration::from_secs(1) / config.fps;
            let wait = interval.saturating_sub(last_encode.elapsed()).max(Duration::from_millis(1));
            match capture.next(wait.as_millis() as u32) {
                Update::Lost => continue 'session,
                Update::Changed => dirty = true,
                Update::Nothing => {}
            }
            let hide = control.hide_pointer.load(Ordering::SeqCst);
            dirty |= std::mem::replace(&mut hidden, hide) != hide;
            let keyframe = control.keyframe.load(Ordering::SeqCst);
            if !capture.has_image || !(dirty || keyframe || encoder.is_none()) || last_encode.elapsed() < interval {
                continue;
            }

            let enc = match &mut encoder {
                Some(e) => e,
                None => match Encoder::new(config) {
                    Ok(e) => {
                        if let Some(h) = &e.sequence_header {
                            stream.set_sequence_header(h);
                        }
                        encoder.insert(e)
                    }
                    Err(e) => {
                        eprintln!("open0: can't start the H.264 encoder: {e}");
                        thread::sleep(RETRY);
                        continue;
                    }
                },
            };
            if control.keyframe.swap(false, Ordering::SeqCst) {
                enc.force_keyframe();
            }

            composed.clone_from(&capture.image);
            if let (true, Some(shape)) = (capture.pointer_visible && !hidden, &capture.pointer) {
                let stride = capture.width as usize * 4;
                let (x, y) = capture.pointer_at;
                pixels::draw_cursor(&mut composed, capture.width, capture.height, stride, shape, x, y);
            }
            let source = Bgra {
                data: &composed,
                width: capture.width,
                height: capture.height,
                stride: capture.width as usize * 4,
            };
            pixels::bgra_to_nv12(&source, config.width, config.height, &mut nv12);
            dirty = false;
            last_encode = Instant::now();

            let pts = started.elapsed().as_micros() as u64;
            match enc.encode(&nv12, pts) {
                Ok(units) => {
                    for unit in units {
                        if !stream.push(&unit.annex_b, unit.pts_micros, config.width, config.height, out) {
                            return; // the session is gone
                        }
                    }
                }
                Err(e) => {
                    eprintln!("open0: encoding failed: {e}");
                    encoder = None;
                }
            }
        }
    }
}

/// The real pipeline on this PC's desktop: Desktop Duplication, NV12, Media Foundation. Ignored
/// by default; CI runs it on the Windows runner. With `OPEN0_VIDEO_DUMP=<path>` it also writes
/// the stream as Annex-B H.264, for checking with a decoder elsewhere.
#[cfg(test)]
mod tests {
    use super::*;
    use open0_host::Desktop;
    use open0_proto::video::VideoCodec;
    use open0_proto::{InputEvent, MessageType};

    #[test]
    #[ignore]
    fn screen_becomes_h264() {
        let sent = Arc::new(Mutex::new(Vec::<(MessageType, Vec<u8>, Instant)>::new()));
        let s = sent.clone();
        let out: VideoOut = Arc::new(move |t, d| {
            s.lock().unwrap().push((t, d, Instant::now()));
            true
        });
        let video = ScreenVideo::start(out);
        let desktop = crate::desktop::WinDesktop::default();
        // Move the pointer so the picture changes.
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
        for f in &formats {
            let p = &f.1;
            eprintln!(
                "format: codec {} {}x{}",
                p[0],
                u16::from_be_bytes([p[1], p[2]]),
                u16::from_be_bytes([p[3], p[4]])
            );
        }
        assert_eq!(sent.first().map(|m| m.0), Some(MessageType::VideoFormat), "a format comes first");
        assert_eq!(formats[0].1[0], VideoCodec::H264 as u8);
        assert!(frames.len() >= 2, "frames: {}", frames.len());
        assert_eq!(frames[0].1[8], 1, "the first frame is a keyframe");
        assert!(frames.iter().any(|f| f.1[8] == 1 && f.2 > asked), "a keyframe after the request");
        assert!(formats.len() >= 2, "Low quality is a new size, so a new format");

        if let Ok(path) = std::env::var("OPEN0_VIDEO_DUMP") {
            // Back to Annex-B: parameter sets from each format, then each frame's NAL units.
            let mut file = Vec::new();
            for (t, p, _) in sent.iter() {
                let units: Vec<&[u8]> = match t {
                    MessageType::VideoFormat => {
                        let (mut at, mut v) = (6, Vec::new());
                        for _ in 0..p[5] {
                            let n = u32::from_be_bytes([p[at], p[at + 1], p[at + 2], p[at + 3]]) as usize;
                            v.push(&p[at + 4..at + 4 + n]);
                            at += 4 + n;
                        }
                        v
                    }
                    MessageType::VideoFrame => {
                        let (mut at, mut v) = (9, Vec::new());
                        while at + 4 <= p.len() {
                            let n = u32::from_be_bytes([p[at], p[at + 1], p[at + 2], p[at + 3]]) as usize;
                            v.push(&p[at + 4..at + 4 + n]);
                            at += 4 + n;
                        }
                        v
                    }
                    _ => vec![],
                };
                for u in units {
                    file.extend_from_slice(&[0, 0, 0, 1]);
                    file.extend_from_slice(u);
                }
            }
            std::fs::write(&path, file).unwrap();
            eprintln!("wrote {path}");
        }
    }
}
