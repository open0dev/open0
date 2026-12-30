// SPDX-License-Identifier: Apache-2.0
//! This computer's screen and input, for the engine's `Desktop`. See "Screen and input" in
//! docs/LINUX.md.
//!
//! The service usually starts before anyone signs in (a user unit with linger), so it can't take
//! the desktop from its own environment. Each time a session starts, it asks where the graphical
//! session is: its own environment first (`open0 serve` run from a terminal on the desktop), then
//! the systemd user manager's, which desktops fill in at sign-in (`dbus-update-activation-environment
//! --systemd`; `open0 install-service` adds an autostart entry that does it on desktops that
//! don't). While nobody is signed in, the screen isn't offered.
//!
//! Backends: X11 (MIT-SHM, XFixes, XTest) in this process, and Wayland (the RemoteDesktop
//! portal and PipeWire) in the `open0-wayland` helper, started per session (`wayland.rs`).

pub mod encoder;
pub mod helper;
pub mod lock;
mod video;
pub mod wayland;
pub mod x11;

use open0_host::{Desktop, Video, VideoOut};
use open0_proto::{DisplayInfo, InputEvent};
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Where the signed-in graphical session is.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SessionEnv {
    /// X11 `DISPLAY`, like `:0`.
    pub display: Option<String>,
    pub xauthority: Option<PathBuf>,
    /// A Wayland session (`WAYLAND_DISPLAY`, or `XDG_SESSION_TYPE=wayland`). Its `DISPLAY`, if any,
    /// is Xwayland, which shows only X11 apps, so it isn't captured.
    pub wayland: bool,
    /// The session's variables the Wayland helper needs (the portal is on its session bus).
    pub vars: Vec<(String, String)>,
}

/// Passed on to `open0-wayland`.
const HELPER_VARS: [&str; 6] = [
    "WAYLAND_DISPLAY",
    "XDG_RUNTIME_DIR",
    "DBUS_SESSION_BUS_ADDRESS",
    "XDG_CURRENT_DESKTOP",
    "XDG_SESSION_TYPE",
    "DISPLAY",
];

impl SessionEnv {
    fn from_vars(get: impl Fn(&str) -> Option<String>) -> SessionEnv {
        let set = |k: &str| get(k).filter(|v| !v.is_empty());
        SessionEnv {
            display: set("DISPLAY"),
            xauthority: set("XAUTHORITY").map(PathBuf::from),
            wayland: set("WAYLAND_DISPLAY").is_some() || set("XDG_SESSION_TYPE").as_deref() == Some("wayland"),
            vars: HELPER_VARS.iter().filter_map(|k| set(k).map(|v| (k.to_string(), v))).collect(),
        }
    }

    fn found(&self) -> bool {
        self.display.is_some() || self.wayland
    }

    /// This process's environment, else the systemd user manager's.
    pub fn find() -> SessionEnv {
        let own = SessionEnv::from_vars(|k| std::env::var(k).ok());
        if own.found() {
            return own;
        }
        let Ok(out) = Command::new("systemctl").args(["--user", "show-environment"]).output() else {
            return own;
        };
        let vars = parse_environment(&String::from_utf8_lossy(&out.stdout));
        SessionEnv::from_vars(|k| vars.get(k).cloned())
    }
}

/// `KEY=value` lines, as `systemctl --user show-environment` prints them (values may be quoted
/// with `$'…'` when they hold odd characters; those aren't the ones needed here).
fn parse_environment(text: &str) -> HashMap<String, String> {
    text.lines()
        .filter_map(|l| l.split_once('='))
        .map(|(k, v)| (k.to_string(), v.trim_matches('\'').to_string()))
        .collect()
}

/// What to say when the screen can't be shared, for the log.
pub fn describe(env: &SessionEnv) -> String {
    match env {
        SessionEnv { wayland: true, .. } if wayland::helper_path().is_some() => {
            "a Wayland desktop, through the screen sharing portal (it asks once at the computer)".into()
        }
        SessionEnv { wayland: true, .. } => {
            "a Wayland desktop, but open0-wayland isn't installed next to open0d".into()
        }
        SessionEnv { display: Some(d), .. } => format!("X11 display {d}"),
        _ => "nobody is signed in to a desktop".into(),
    }
}

/// The desktop, found again when it goes away (sign out, sign in).
pub struct LinuxDesktop {
    input: Mutex<Option<x11::Input>>,
    helpers: Arc<wayland::Helpers>,
    /// The last time `available` looked, and what it found; looking runs `systemctl`.
    checked: Mutex<Option<(Instant, Option<SessionEnv>)>>,
    /// The last time `blocker` looked, and what it found; looking loads OpenH264.
    blocked: Mutex<Option<(Instant, Option<String>)>>,
    log: Arc<dyn Fn(&str) + Send + Sync>,
}

impl LinuxDesktop {
    pub fn new(log: Arc<dyn Fn(&str) + Send + Sync>) -> LinuxDesktop {
        LinuxDesktop {
            input: Mutex::new(None),
            helpers: Arc::default(),
            checked: Mutex::new(None),
            blocked: Mutex::new(None),
            log,
        }
    }

    /// The session, if there is one that can be shared now: X11 that answers, or Wayland with
    /// the helper installed.
    fn env(&self) -> Option<SessionEnv> {
        let mut checked = self.checked.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, env)) = &*checked {
            if at.elapsed() < Duration::from_secs(2) {
                return env.clone();
            }
        }
        let env = SessionEnv::find();
        let usable = if env.wayland {
            wayland::helper_path().is_some().then_some(env)
        } else {
            (env.display.is_some() && x11::Screen::connect(&env).is_ok()).then_some(env)
        };
        *checked = Some((Instant::now(), usable.clone()));
        usable
    }

    /// What has to be done at the computer before its screen can be shared, if anything.
    fn blocker(&self, env: &SessionEnv) -> Option<String> {
        let mut blocked = self.blocked.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, b)) = &*blocked {
            if at.elapsed() < Duration::from_secs(2) {
                return b.clone();
            }
        }
        let b = if encoder::load().is_err() {
            Some("Screen sharing needs OpenH264 on this computer. At the computer, run: open0 get-openh264".to_string())
        } else if env.wayland && !wayland::screen_allowed() {
            Some(
                "Screen sharing isn't allowed on this computer yet. At the computer, run: open0 allow-screen"
                    .to_string(),
            )
        } else {
            None
        };
        *blocked = Some((Instant::now(), b.clone()));
        b
    }

    fn with_input(&self, f: impl FnOnce(&mut x11::Input)) {
        let mut input = self.input.lock().unwrap_or_else(|e| e.into_inner());
        if input.as_ref().is_none_or(|i| !i.alive()) {
            *input = self.env().filter(|e| !e.wayland).and_then(|env| match x11::Input::connect(&env) {
                Ok(i) => Some(i),
                Err(e) => {
                    (self.log)(&format!("Can't send input to the desktop: {e}"));
                    None
                }
            });
        }
        if let Some(i) = input.as_mut() {
            f(i);
        }
    }
}

impl Desktop for LinuxDesktop {
    fn available(&self) -> bool {
        self.env().is_some_and(|env| self.blocker(&env).is_none())
    }

    fn unavailable_reason(&self) -> Option<String> {
        self.blocker(&self.env()?)
    }

    fn locked(&self) -> Option<bool> {
        self.env()?;
        lock::locked()
    }

    fn unlock(&self, password: &str) -> open0_proto::unlock::UnlockOutcome {
        lock::unlock(&crate::current_user(), password)
    }

    fn displays(&self) -> Vec<DisplayInfo> {
        let size = match self.env() {
            Some(env) if env.wayland => {
                self.helpers.last_size.lock().unwrap_or_else(|e| e.into_inner()).map(|r| (r.width, r.height))
            }
            Some(env) => x11::Screen::connect(&env).ok().map(|s| (s.width, s.height)),
            None => None,
        };
        let (w, h) = size.unwrap_or((1920, 1080));
        vec![DisplayInfo { id: 1, name: "Display".into(), pixel_width: w as i64, pixel_height: h as i64 }]
    }

    fn input(&self, event: &InputEvent, command_as_control: bool) {
        if self.env().is_some_and(|e| e.wayland) {
            self.helpers.input(event, command_as_control);
        } else {
            self.with_input(|i| i.send(event, command_as_control));
        }
    }

    fn start_video(&self, out: VideoOut) -> Box<dyn Video> {
        match self.env() {
            // The portal can't be asked while the desktop is locked: asking then fails, and can lose
            // the choice made at the computer. Wait for the unlock (from the app, or anywhere).
            Some(env) if env.wayland && lock::locked() == Some(true) => {
                (self.log)("The desktop is locked: the picture starts once it's unlocked.");
                Box::new(AfterUnlock::start(self.helpers.clone(), env, out, self.log.clone()))
            }
            Some(env) if env.wayland => self.helpers.start(&env, out, self.log.clone()),
            Some(env) => Box::new(video::ScreenVideo::start(env, out, self.log.clone())),
            None => Box::new(open0_host::NoVideo),
        }
    }
}

type Log = Arc<dyn Fn(&str) + Send + Sync>;

/// A Wayland picture that starts once the desktop is unlocked.
struct AfterUnlock {
    inner: Arc<Mutex<Option<Box<dyn Video>>>>,
    stopped: Arc<std::sync::atomic::AtomicBool>,
    /// The client asked for no pointer, perhaps while there was no picture yet.
    hide_pointer: Arc<std::sync::atomic::AtomicBool>,
}

impl AfterUnlock {
    fn start(helpers: Arc<wayland::Helpers>, env: SessionEnv, out: VideoOut, log: Log) -> AfterUnlock {
        use std::sync::atomic::Ordering;
        let me = AfterUnlock { inner: Arc::default(), stopped: Arc::default(), hide_pointer: Arc::default() };
        let (inner, stopped, hide) = (me.inner.clone(), me.stopped.clone(), me.hide_pointer.clone());
        std::thread::spawn(move || {
            while !stopped.load(Ordering::SeqCst) && lock::locked() == Some(true) {
                std::thread::sleep(Duration::from_secs(1));
            }
            let mut slot = inner.lock().unwrap_or_else(|e| e.into_inner());
            if !stopped.load(Ordering::SeqCst) {
                let video = helpers.start(&env, out, log);
                if hide.load(Ordering::SeqCst) {
                    video.set_pointer(false);
                }
                *slot = Some(video);
            }
        });
        me
    }
}

impl Video for AfterUnlock {
    fn request_keyframe(&self) {
        if let Some(v) = &*self.inner.lock().unwrap_or_else(|e| e.into_inner()) {
            v.request_keyframe();
        }
    }
    fn set_quality(&self, level: open0_proto::QualityLevel) {
        if let Some(v) = &*self.inner.lock().unwrap_or_else(|e| e.into_inner()) {
            v.set_quality(level);
        }
    }
    fn set_pointer(&self, shown: bool) {
        // Under the lock, so the thread above either sees this or has a picture to tell.
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        self.hide_pointer.store(!shown, std::sync::atomic::Ordering::SeqCst);
        if let Some(v) = &*inner {
            v.set_pointer(shown);
        }
    }
    fn stop(&self) {
        self.stopped.store(true, std::sync::atomic::Ordering::SeqCst);
        if let Some(v) = self.inner.lock().unwrap_or_else(|e| e.into_inner()).take() {
            v.stop();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_env_from_systemd() {
        let vars =
            parse_environment("HOME=/home/u\nDISPLAY=:0\nXAUTHORITY=/run/user/1000/gdm/Xauthority\nLANG=C.UTF-8\n");
        let env = SessionEnv::from_vars(|k| vars.get(k).cloned());
        assert_eq!(env.display.as_deref(), Some(":0"));
        assert_eq!(env.vars, vec![("DISPLAY".to_string(), ":0".to_string())]);
        assert_eq!(env.xauthority.as_deref(), Some(std::path::Path::new("/run/user/1000/gdm/Xauthority")));
        assert!(!env.wayland);

        let vars = parse_environment("DISPLAY=:0\nWAYLAND_DISPLAY=wayland-0\n");
        assert!(SessionEnv::from_vars(|k| vars.get(k).cloned()).wayland);
        let none = SessionEnv::from_vars(|_| None);
        assert!(!none.found());
        assert_eq!(describe(&none), "nobody is signed in to a desktop");
    }
}
