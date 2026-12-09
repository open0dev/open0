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
//! Backends: X11 (XGetImage, XFixes, XTest) today. Wayland (the RemoteDesktop portal and
//! PipeWire) is next; until then a Wayland session isn't offered.

pub mod encoder;
mod video;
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
}

impl SessionEnv {
    fn from_vars(get: impl Fn(&str) -> Option<String>) -> SessionEnv {
        let set = |k: &str| get(k).filter(|v| !v.is_empty());
        SessionEnv {
            display: set("DISPLAY"),
            xauthority: set("XAUTHORITY").map(PathBuf::from),
            wayland: set("WAYLAND_DISPLAY").is_some() || set("XDG_SESSION_TYPE").as_deref() == Some("wayland"),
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
        SessionEnv { wayland: true, .. } => {
            "the desktop is a Wayland session; Open0 shares X11 desktops for now (Wayland is next)".into()
        }
        SessionEnv { display: Some(d), .. } => format!("X11 display {d}"),
        _ => "nobody is signed in to a desktop".into(),
    }
}

/// The desktop, found again when it goes away (sign out, sign in).
pub struct LinuxDesktop {
    input: Mutex<Option<x11::Input>>,
    /// The last time `available` looked, and what it found; looking runs `systemctl`.
    checked: Mutex<Option<(Instant, Option<SessionEnv>)>>,
    log: Arc<dyn Fn(&str) + Send + Sync>,
}

impl LinuxDesktop {
    pub fn new(log: Arc<dyn Fn(&str) + Send + Sync>) -> LinuxDesktop {
        LinuxDesktop { input: Mutex::new(None), checked: Mutex::new(None), log }
    }

    /// The X11 session, if there is one that can be shared now.
    fn x11_env(&self) -> Option<SessionEnv> {
        let mut checked = self.checked.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, env)) = &*checked {
            if at.elapsed() < Duration::from_secs(2) {
                return env.clone();
            }
        }
        let env = SessionEnv::find();
        let usable = (!env.wayland && env.display.is_some() && x11::Screen::connect(&env).is_ok()).then_some(env);
        *checked = Some((Instant::now(), usable.clone()));
        usable
    }

    fn with_input(&self, f: impl FnOnce(&mut x11::Input)) {
        let mut input = self.input.lock().unwrap_or_else(|e| e.into_inner());
        if input.as_ref().is_none_or(|i| !i.alive()) {
            *input = self.x11_env().and_then(|env| match x11::Input::connect(&env) {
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
        self.x11_env().is_some()
    }

    fn displays(&self) -> Vec<DisplayInfo> {
        let size = self.x11_env().and_then(|env| x11::Screen::connect(&env).ok()).map(|s| (s.width, s.height));
        let (w, h) = size.unwrap_or((0, 0));
        vec![DisplayInfo { id: 1, name: "Display".into(), pixel_width: w as i64, pixel_height: h as i64 }]
    }

    fn input(&self, event: &InputEvent, command_as_control: bool) {
        self.with_input(|i| i.send(event, command_as_control));
    }

    fn start_video(&self, out: VideoOut) -> Box<dyn Video> {
        match self.x11_env() {
            Some(env) => Box::new(video::ScreenVideo::start(env, out, self.log.clone())),
            None => Box::new(open0_host::NoVideo),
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
        assert_eq!(env.xauthority.as_deref(), Some(std::path::Path::new("/run/user/1000/gdm/Xauthority")));
        assert!(!env.wayland);

        let vars = parse_environment("DISPLAY=:0\nWAYLAND_DISPLAY=wayland-0\n");
        assert!(SessionEnv::from_vars(|k| vars.get(k).cloned()).wayland);
        let none = SessionEnv::from_vars(|_| None);
        assert!(!none.found());
        assert_eq!(describe(&none), "nobody is signed in to a desktop");
    }
}
