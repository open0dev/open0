// SPDX-License-Identifier: Apache-2.0
//! An X11 desktop: the root window's picture (MIT-SHM when the server has it, else GetImage),
//! the pointer from XFixes, and input through XTest. X11 asks nobody, so this works unattended.

use super::SessionEnv;
use open0_host::pixels::CursorShape;
use open0_proto::keymap::evdev_code;
use open0_proto::{InputEvent, MouseButton};
use std::collections::HashSet;
use std::io;
use std::os::fd::FromRawFd;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use x11rb::connection::{Connection, RequestConnection};
use x11rb::protocol::shm::{self, ConnectionExt as _};
use x11rb::protocol::xfixes::ConnectionExt as _;
use x11rb::protocol::xproto::{ConnectionExt as _, ImageFormat, Window};
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::rust_connection::{DefaultStream, RustConnection};
use x11rb::wrapper::ConnectionExt as _;

fn other(e: impl std::fmt::Display) -> io::Error {
    io::Error::other(e.to_string())
}

/// `:0`, `:1.0` → (display 0, screen 0). Only local displays: the service shares the computer
/// it runs on.
fn parse_display(name: &str) -> Option<(u16, usize)> {
    let rest = name.strip_prefix(':').or_else(|| name.strip_prefix("unix:"))?;
    let (d, s) = rest.split_once('.').unwrap_or((rest, "0"));
    Some((d.parse().ok()?, s.parse().ok()?))
}

/// The MIT-MAGIC-COOKIE-1 for `display` in an Xauthority file: (name, data).
fn read_cookie(path: &Path, display: u16) -> Option<(Vec<u8>, Vec<u8>)> {
    let data = std::fs::read(path).ok()?;
    let mut at = 0usize;
    let field = |at: &mut usize| -> Option<Vec<u8>> {
        let n = u16::from_be_bytes([*data.get(*at)?, *data.get(*at + 1)?]) as usize;
        let v = data.get(*at + 2..*at + 2 + n)?.to_vec();
        *at += 2 + n;
        Some(v)
    };
    let want = display.to_string().into_bytes();
    let mut fallback = None;
    while at + 2 <= data.len() {
        let family = u16::from_be_bytes([data[at], data[at + 1]]);
        at += 2;
        let (_address, number, name, cookie) = (field(&mut at)?, field(&mut at)?, field(&mut at)?, field(&mut at)?);
        // 256 = local (a Unix socket), 65535 = any address.
        let local = family == 256 || family == 65535;
        if name == b"MIT-MAGIC-COOKIE-1" && (number == want || number.is_empty()) {
            if local {
                return Some((name, cookie));
            }
            fallback.get_or_insert((name, cookie));
        }
    }
    fallback
}

fn default_xauthority() -> Option<PathBuf> {
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".Xauthority"))
}

/// A connection to the session's X server, made from its `DISPLAY` and `XAUTHORITY` (which
/// aren't this process's own when the service started before sign-in).
pub fn connect(env: &SessionEnv) -> io::Result<(RustConnection, usize)> {
    let name = env.display.as_deref().ok_or_else(|| other("no DISPLAY"))?;
    let (display, screen) = parse_display(name).ok_or_else(|| other(format!("can't use DISPLAY {name}")))?;
    let stream = UnixStream::connect(format!("/tmp/.X11-unix/X{display}"))?;
    let (stream, _) = DefaultStream::from_unix_stream(stream)?;
    let cookie = env.xauthority.clone().or_else(default_xauthority).and_then(|p| read_cookie(&p, display));
    let (auth_name, auth_data) = cookie.unwrap_or_default();
    let conn = RustConnection::connect_to_stream_with_auth_info(stream, screen, auth_name, auth_data).map_err(other)?;
    Ok((conn, screen))
}

/// One frame update, as `Capture::next` reports it.
pub struct Screen {
    conn: RustConnection,
    root: Window,
    pub width: u32,
    pub height: u32,
    shm: Option<Shm>,
    /// The picture, BGRA, `width * 4` bytes a row.
    pub image: Vec<u8>,
    pub pointer: Option<CursorShape>,
    /// The pointer image's top left, in screen pixels.
    pub pointer_at: (i32, i32),
    cursor_serial: u32,
    has_xfixes: bool,
    /// MIT-SHM failed once: GetImage from then on.
    no_shm: bool,
}

/// A shared memory segment the X server writes the picture into.
struct Shm {
    seg: shm::Seg,
    ptr: *mut u8,
    len: usize,
}

// The segment is only touched by the thread that owns the `Screen`.
unsafe impl Send for Shm {}

impl Drop for Shm {
    fn drop(&mut self) {
        unsafe { libc::munmap(self.ptr.cast(), self.len) };
    }
}

impl Screen {
    pub fn connect(env: &SessionEnv) -> io::Result<Screen> {
        let (conn, screen) = connect(env)?;
        let s = &conn.setup().roots[screen];
        let (root, width, height) = (s.root, s.width_in_pixels as u32, s.height_in_pixels as u32);
        if s.root_depth != 24 && s.root_depth != 32 {
            return Err(other(format!("the screen's colour depth is {}, Open0 needs 24", s.root_depth)));
        }
        let has_xfixes =
            conn.extension_information(x11rb::protocol::xfixes::X11_EXTENSION_NAME).ok().flatten().is_some()
                && conn.xfixes_query_version(5, 0).ok().and_then(|c| c.reply().ok()).is_some();
        Ok(Screen {
            conn,
            root,
            width,
            height,
            shm: None,
            image: Vec::new(),
            pointer: None,
            pointer_at: (0, 0),
            cursor_serial: u32::MAX,
            has_xfixes,
            no_shm: std::env::var_os("OPEN0_NO_SHM").is_some_and(|v| v == "1"),
        })
    }

    /// A memfd the size of one frame, shared with the X server. None when the server can't
    /// (a remote display, an old server): GetImage then.
    fn make_shm(&self) -> Option<Shm> {
        let version = self.conn.shm_query_version().ok()?.reply().ok()?;
        if version.major_version < 1 || (version.major_version == 1 && version.minor_version < 2) {
            return None;
        }
        let len = self.width as usize * self.height as usize * 4;
        unsafe {
            let fd = libc::memfd_create(c"open0-screen".as_ptr(), libc::MFD_CLOEXEC);
            if fd < 0 {
                return None;
            }
            if libc::ftruncate(fd, len as libc::off_t) != 0 {
                libc::close(fd);
                return None;
            }
            let ptr = libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ, libc::MAP_SHARED, fd, 0);
            let dup = libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0);
            libc::close(fd);
            if ptr == libc::MAP_FAILED || dup < 0 {
                return None;
            }
            let seg = self.conn.generate_id().ok()?;
            let owned = std::os::fd::OwnedFd::from_raw_fd(dup);
            let ok = self.conn.shm_attach_fd(seg, owned, false).ok()?.check().is_ok();
            let shm = Shm { seg, ptr: ptr.cast(), len };
            ok.then_some(shm)
        }
    }

    /// Takes the picture and the pointer. Returns whether either changed since the last one.
    pub fn grab(&mut self) -> io::Result<bool> {
        let len = self.width as usize * self.height as usize * 4;
        if self.shm.is_none() && !self.no_shm {
            self.shm = self.make_shm();
            self.no_shm = self.shm.is_none();
        }
        let mut changed = false;
        if let Some(shm) = &self.shm {
            let reply = self
                .conn
                .shm_get_image(
                    self.root,
                    0,
                    0,
                    self.width as u16,
                    self.height as u16,
                    !0,
                    ImageFormat::Z_PIXMAP.into(),
                    shm.seg,
                    0,
                )
                .map_err(other)?
                .reply();
            if reply.is_err() {
                // Some servers refuse it (a nested or remote one): fall back for good.
                self.shm = None;
                self.no_shm = true;
                return self.grab();
            }
            let data = unsafe { std::slice::from_raw_parts(shm.ptr, len) };
            if self.image.as_slice() != data {
                self.image.clear();
                self.image.extend_from_slice(data);
                changed = true;
            }
        } else {
            let reply = self
                .conn
                .get_image(ImageFormat::Z_PIXMAP, self.root, 0, 0, self.width as u16, self.height as u16, !0)
                .map_err(other)?
                .reply()
                .map_err(other)?;
            if reply.data.len() < len {
                return Err(other("the X server sent a short picture"));
            }
            if self.image.as_slice() != &reply.data[..len] {
                self.image = reply.data;
                self.image.truncate(len);
                changed = true;
            }
        }
        // X11 leaves the padding byte undefined; the encoder ignores it, the cursor blend doesn't.
        if self.has_xfixes {
            let c = self.conn.xfixes_get_cursor_image().map_err(other)?.reply().map_err(other)?;
            let at = (c.x as i32 - c.xhot as i32, c.y as i32 - c.yhot as i32);
            if c.cursor_serial != self.cursor_serial {
                self.cursor_serial = c.cursor_serial;
                self.pointer = Some(cursor_shape(c.width as u32, c.height as u32, &c.cursor_image));
                changed = true;
            }
            if at != self.pointer_at {
                self.pointer_at = at;
                changed = true;
            }
        }
        Ok(changed)
    }

    /// Whether the screen's size changed (a monitor added, a resolution change): make a new one.
    pub fn resized(&self) -> bool {
        let Ok(Ok(g)) = self.conn.get_geometry(self.root).map(|c| c.reply()) else { return true };
        g.width as u32 != self.width || g.height as u32 != self.height
    }
}

/// XFixes gives premultiplied ARGB, one u32 per pixel; `draw_cursor` takes straight BGRA.
fn cursor_shape(width: u32, height: u32, argb: &[u32]) -> CursorShape {
    let mut data = Vec::with_capacity(argb.len() * 4);
    for &p in argb {
        let a = (p >> 24) as u8;
        let un = |c: u32| -> u8 {
            let c = (c & 0xFF) as u16;
            if a == 0 {
                0
            } else {
                (c * 255 / a as u16).min(255) as u8
            }
        };
        data.extend_from_slice(&[un(p), un(p >> 8), un(p >> 16), a]);
    }
    CursorShape::Color { width, height, pitch: width as usize * 4, data }
}

const KEY_PRESS: u8 = 2;
const KEY_RELEASE: u8 = 3;
const BUTTON_PRESS: u8 = 4;
const BUTTON_RELEASE: u8 = 5;
const MOTION: u8 = 6;
/// Points of scrolling per wheel click.
const POINTS_PER_CLICK: f64 = 20.0;
/// X11 key codes are evdev codes plus 8.
const EVDEV_OFFSET: u16 = 8;
/// XK_Shift_L.
const SHIFT_KEYSYM: u32 = 0xFFE1;

/// Input through XTest, on its own connection.
pub struct Input {
    conn: RustConnection,
    root: Window,
    width: u32,
    height: u32,
    held_keys: HashSet<u8>,
    held_buttons: HashSet<u8>,
    wheel: (f64, f64),
    /// For typing text: the keyboard map, read once.
    map: Option<KeyMap>,
}

struct KeyMap {
    min: u8,
    per: usize,
    syms: Vec<u32>,
}

impl Input {
    pub fn connect(env: &SessionEnv) -> io::Result<Input> {
        let (conn, screen) = connect(env)?;
        conn.xtest_get_version(2, 2).map_err(other)?.reply().map_err(|_| other("the X server has no XTest"))?;
        let s = &conn.setup().roots[screen];
        let (root, width, height) = (s.root, s.width_in_pixels as u32, s.height_in_pixels as u32);
        Ok(Input {
            conn,
            root,
            width,
            height,
            held_keys: HashSet::new(),
            held_buttons: HashSet::new(),
            wheel: (0.0, 0.0),
            map: None,
        })
    }

    /// False once the X server has gone (sign out): make a new one.
    pub fn alive(&self) -> bool {
        self.conn.get_input_focus().map(|c| c.reply().is_ok()).unwrap_or(false)
    }

    fn fake(&self, kind: u8, detail: u8, x: i16, y: i16) {
        let _ = self.conn.xtest_fake_input(kind, detail, x11rb::CURRENT_TIME, self.root, x, y, 0);
    }

    fn key(&mut self, code: u8, down: bool) {
        if down {
            self.held_keys.insert(code);
        } else {
            self.held_keys.remove(&code);
        }
        self.fake(if down { KEY_PRESS } else { KEY_RELEASE }, code, 0, 0);
    }

    fn button(&mut self, b: u8, down: bool) {
        if down {
            self.held_buttons.insert(b);
        } else {
            self.held_buttons.remove(&b);
        }
        self.fake(if down { BUTTON_PRESS } else { BUTTON_RELEASE }, b, 0, 0);
    }

    fn click(&mut self, b: u8, times: i64) {
        for _ in 0..times.clamp(0, 50) {
            self.fake(BUTTON_PRESS, b, 0, 0);
            self.fake(BUTTON_RELEASE, b, 0, 0);
        }
    }

    pub fn send(&mut self, event: &InputEvent, command_as_control: bool) {
        match *event {
            InputEvent::PointerMove { x, y } => {
                let px = (x.clamp(0.0, 1.0) * (self.width.max(1) - 1) as f64).round() as i16;
                let py = (y.clamp(0.0, 1.0) * (self.height.max(1) - 1) as f64).round() as i16;
                self.fake(MOTION, 0, px, py);
            }
            InputEvent::PointerDelta { dx, dy } => {
                // Relative motion: detail 1 means x and y are offsets.
                self.fake(
                    MOTION,
                    1,
                    dx.round().clamp(-10_000.0, 10_000.0) as i16,
                    dy.round().clamp(-10_000.0, 10_000.0) as i16,
                );
            }
            InputEvent::Button { button, down, .. } => {
                // X11 counts double clicks itself, from timing.
                let b = match button {
                    MouseButton::Left => 1,
                    MouseButton::Middle => 2,
                    MouseButton::Right => 3,
                };
                self.button(b, down);
            }
            InputEvent::Scroll { dx, dy, .. } => {
                // Fingers down (dy > 0) reveals what's above: wheel up (button 4). Fingers right
                // reveals what's on the left: button 6.
                self.wheel.0 += dx / POINTS_PER_CLICK;
                self.wheel.1 += dy / POINTS_PER_CLICK;
                let (h, v) = (self.wheel.0.trunc(), self.wheel.1.trunc());
                self.wheel.0 -= h;
                self.wheel.1 -= v;
                if v > 0.0 {
                    self.click(4, v as i64);
                } else if v < 0.0 {
                    self.click(5, -v as i64);
                }
                if h > 0.0 {
                    self.click(6, h as i64);
                } else if h < 0.0 {
                    self.click(7, -h as i64);
                }
            }
            InputEvent::Key { hid_usage, down } => {
                let Some(code) = evdev_code(hid_usage, command_as_control) else { return };
                let code = code + EVDEV_OFFSET;
                if code <= 255 {
                    self.key(code as u8, down);
                }
            }
            InputEvent::Text { ref text } => self.type_text(text),
            InputEvent::ReleaseAll {} => {
                for k in std::mem::take(&mut self.held_keys) {
                    self.fake(KEY_RELEASE, k, 0, 0);
                }
                for b in std::mem::take(&mut self.held_buttons) {
                    self.fake(BUTTON_RELEASE, b, 0, 0);
                }
                self.wheel = (0.0, 0.0);
            }
        }
        let _ = self.conn.flush();
    }

    fn keymap(&mut self) -> Option<&KeyMap> {
        if self.map.is_none() {
            let setup = self.conn.setup();
            let (min, max) = (setup.min_keycode, setup.max_keycode);
            let reply = self.conn.get_keyboard_mapping(min, max - min + 1).ok()?.reply().ok()?;
            self.map = Some(KeyMap { min, per: reply.keysyms_per_keycode as usize, syms: reply.keysyms });
        }
        self.map.as_ref()
    }

    /// Types text the way xdotool does: a key that already makes the character (with Shift if
    /// needed), else a spare key code remapped to it for the moment.
    fn type_text(&mut self, text: &str) {
        let shift = self.find_key(SHIFT_KEYSYM).map(|(k, _)| k);
        let mut spare = None;
        for ch in text.chars().take(4096) {
            let sym = match ch {
                '\n' | '\r' => 0xFF0D, // Return
                '\t' => 0xFF09,
                '\u{8}' => 0xFF08,
                c if (' '..='~').contains(&c) || ('\u{A0}'..='\u{FF}').contains(&c) => c as u32,
                c => 0x0100_0000 + c as u32,
            };
            match self.find_key(sym) {
                Some((code, shifted)) => {
                    if shifted {
                        if let Some(s) = shift {
                            self.fake(KEY_PRESS, s, 0, 0);
                        }
                    }
                    self.fake(KEY_PRESS, code, 0, 0);
                    self.fake(KEY_RELEASE, code, 0, 0);
                    if shifted {
                        if let Some(s) = shift {
                            self.fake(KEY_RELEASE, s, 0, 0);
                        }
                    }
                }
                None => {
                    let Some(code) = spare.or_else(|| self.spare_key()) else { continue };
                    spare = Some(code);
                    let per = self.map.as_ref().map_or(1, |m| m.per) as u8;
                    let syms = vec![sym; per as usize];
                    let _ = self.conn.change_keyboard_mapping(1, code, per, &syms);
                    let _ = self.conn.sync();
                    self.fake(KEY_PRESS, code, 0, 0);
                    self.fake(KEY_RELEASE, code, 0, 0);
                    let _ = self.conn.sync();
                }
            }
        }
        if let Some(code) = spare {
            let per = self.map.as_ref().map_or(1, |m| m.per) as u8;
            let _ = self.conn.change_keyboard_mapping(1, code, per, &vec![0; per as usize]);
        }
    }

    /// The key code for `sym` without Shift (false) or with it (true).
    fn find_key(&mut self, sym: u32) -> Option<(u8, bool)> {
        let map = self.keymap()?;
        for (i, row) in map.syms.chunks(map.per.max(1)).enumerate() {
            for (level, s) in row.iter().take(2).enumerate() {
                if *s == sym {
                    return Some((map.min + i as u8, level == 1));
                }
            }
        }
        None
    }

    /// A key code with nothing on it.
    fn spare_key(&mut self) -> Option<u8> {
        let map = self.keymap()?;
        let found = map.syms.chunks(map.per.max(1)).enumerate().rev().find(|(_, row)| row.iter().all(|s| *s == 0));
        found.map(|(i, _)| map.min + i as u8)
    }
}

/// The pointer's position (for tests).
pub fn pointer(env: &SessionEnv) -> io::Result<(i16, i16)> {
    let (conn, screen) = connect(env)?;
    let root = conn.setup().roots[screen].root;
    let r = conn.query_pointer(root).map_err(other)?.reply().map_err(other)?;
    Ok((r.root_x, r.root_y))
}

#[cfg(test)]
mod tests {
    use super::*;
    use open0_proto::keymap::hid;

    #[test]
    fn display_names() {
        assert_eq!(parse_display(":0"), Some((0, 0)));
        assert_eq!(parse_display(":1.0"), Some((1, 0)));
        assert_eq!(parse_display("unix:2"), Some((2, 0)));
        assert_eq!(parse_display("host:0"), None);
    }

    #[test]
    fn xauthority_cookie() {
        // xauth -f file add <host>/unix:0 MIT-MAGIC-COOKIE-1 00112233
        let mut f = Vec::new();
        let push = |f: &mut Vec<u8>, b: &[u8]| {
            f.extend_from_slice(&(b.len() as u16).to_be_bytes());
            f.extend_from_slice(b);
        };
        f.extend_from_slice(&256u16.to_be_bytes());
        push(&mut f, b"box");
        push(&mut f, b"1");
        push(&mut f, b"MIT-MAGIC-COOKIE-1");
        push(&mut f, &[9, 9]);
        f.extend_from_slice(&256u16.to_be_bytes());
        push(&mut f, b"box");
        push(&mut f, b"0");
        push(&mut f, b"MIT-MAGIC-COOKIE-1");
        push(&mut f, &[0, 0x11, 0x22, 0x33]);
        let path = std::env::temp_dir().join(format!("open0-xauth-{}", std::process::id()));
        std::fs::write(&path, f).unwrap();
        assert_eq!(read_cookie(&path, 0), Some((b"MIT-MAGIC-COOKIE-1".to_vec(), vec![0, 0x11, 0x22, 0x33])));
        assert_eq!(read_cookie(&path, 1).map(|c| c.1), Some(vec![9, 9]));
        assert_eq!(read_cookie(&path, 2), None);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn cursor_unpremultiplied() {
        // Half transparent red, premultiplied: A=0x80, R=0x80.
        let CursorShape::Color { data, .. } = cursor_shape(1, 1, &[0x8080_0000]) else { panic!() };
        assert_eq!(data, vec![0, 0, 255, 0x80]);
    }

    #[test]
    fn modifiers_have_x_codes() {
        // Command → Control_L (evdev 29 + 8).
        assert_eq!(evdev_code(hid::LEFT_GUI, true).map(|c| c + EVDEV_OFFSET), Some(37));
    }
}
