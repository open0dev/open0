// SPDX-License-Identifier: Apache-2.0
//! The service's side of a Wayland screen: it starts `open0-wayland` (next to `open0d`) for each
//! screen session, passes the helper's video on to the session and the session's input and
//! requests to the helper (`helper.rs`). The helper does the portal, PipeWire and encoding.

use super::helper::{self, Command, Ready};
use super::SessionEnv;
use open0_host::{Video, VideoOut};
use open0_proto::{InputEvent, MessageType, QualityLevel};
use std::io::{BufWriter, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command as Process, Stdio};
use std::sync::{Arc, Mutex, Weak};
use std::thread;

type Log = Arc<dyn Fn(&str) + Send + Sync>;

/// `open0-wayland` next to this program, or `OPEN0_WAYLAND_HELPER`.
pub fn helper_path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("OPEN0_WAYLAND_HELPER") {
        return Some(PathBuf::from(p));
    }
    let p = std::env::current_exe().ok()?.parent()?.join("open0-wayland");
    p.exists().then_some(p)
}

/// Where the helper keeps the portal's restore token: the choice made at the computer.
pub fn token_path() -> Option<PathBuf> {
    let config = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?;
    Some(config.join("open0/portal-token"))
}

/// Written by the helper when the desktop allowed sharing but can't remember it, so it asks at the
/// computer each time.
pub fn asks_path() -> Option<PathBuf> {
    Some(token_path()?.with_file_name("portal-asks"))
}

/// Whether someone allowed screen sharing at the computer (`open0 allow-screen`).
pub fn screen_allowed() -> bool {
    let token = token_path().and_then(|p| std::fs::read_to_string(p).ok()).is_some_and(|t| !t.trim().is_empty());
    token || asks_path().is_some_and(|p| p.exists())
}

/// The helper of the newest screen session, which input goes to.
#[derive(Default)]
pub struct Helpers {
    current: Mutex<Weak<Running>>,
    /// The size the last helper reported, for `displays`.
    pub last_size: Mutex<Option<Ready>>,
}

struct Running {
    stdin: Mutex<BufWriter<ChildStdin>>,
    child: Mutex<Child>,
}

impl Running {
    fn send(&self, c: &Command) {
        let mut w = self.stdin.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(line) = serde_json::to_string(c) {
            let _ = writeln!(w, "{line}").and_then(|()| w.flush());
        }
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        let mut child = self.child.lock().unwrap_or_else(|e| e.into_inner());
        let _ = child.kill();
        let _ = child.wait();
    }
}

impl Helpers {
    pub fn input(&self, event: &InputEvent, command_as_control: bool) {
        let current = self.current.lock().unwrap_or_else(|e| e.into_inner()).upgrade();
        if let Some(r) = current {
            r.send(&Command::Input { event: event.clone(), command_as_control });
        }
    }

    pub fn start(self: &Arc<Self>, env: &SessionEnv, out: VideoOut, log: Log) -> Box<dyn Video> {
        let Some(path) = helper_path() else {
            log("Can't share this Wayland desktop: open0-wayland isn't installed next to open0d.");
            return Box::new(open0_host::NoVideo);
        };
        let mut cmd = Process::new(&path);
        cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());
        for (k, v) in &env.vars {
            cmd.env(k, v);
        }
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                log(&format!("Can't start {}: {e}", path.display()));
                return Box::new(open0_host::NoVideo);
            }
        };
        let (Some(stdin), Some(mut stdout)) = (child.stdin.take(), child.stdout.take()) else {
            return Box::new(open0_host::NoVideo);
        };
        let running = Arc::new(Running { stdin: Mutex::new(BufWriter::new(stdin)), child: Mutex::new(child) });
        *self.current.lock().unwrap_or_else(|e| e.into_inner()) = Arc::downgrade(&running);

        let (r, me) = (Arc::downgrade(&running), self.clone());
        thread::spawn(move || {
            while let Ok(Some((kind, payload))) = helper::read_frame(&mut stdout) {
                match kind {
                    helper::HELPER_LOG => log(&String::from_utf8_lossy(&payload)),
                    helper::HELPER_FAILED => {
                        log(&format!("Can't share the screen: {}", String::from_utf8_lossy(&payload)));
                    }
                    helper::HELPER_READY => {
                        if let Ok(ready) = serde_json::from_slice::<Ready>(&payload) {
                            *me.last_size.lock().unwrap_or_else(|e| e.into_inner()) = Some(ready);
                        }
                    }
                    k if k == MessageType::VideoFormat as u8 || k == MessageType::VideoFrame as u8 => {
                        let t = if k == MessageType::VideoFormat as u8 {
                            MessageType::VideoFormat
                        } else {
                            MessageType::VideoFrame
                        };
                        if !out(t, payload) {
                            break; // the session is gone
                        }
                    }
                    _ => {}
                }
            }
            drop(r.upgrade()); // the helper ends with its last holder
        });
        Box::new(HelperVideo { running: Mutex::new(Some(running)) })
    }
}

struct HelperVideo {
    running: Mutex<Option<Arc<Running>>>,
}

impl HelperVideo {
    fn send(&self, c: Command) {
        if let Some(r) = self.running.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            r.send(&c);
        }
    }
}

impl Video for HelperVideo {
    fn request_keyframe(&self) {
        self.send(Command::Keyframe);
    }
    fn set_quality(&self, level: QualityLevel) {
        self.send(Command::Quality { level });
    }
    fn set_pointer(&self, shown: bool) {
        self.send(Command::Pointer { shown });
    }
    fn stop(&self) {
        // Dropping the last hold kills the helper, which ends the portal session.
        self.running.lock().unwrap_or_else(|e| e.into_inner()).take();
    }
}
