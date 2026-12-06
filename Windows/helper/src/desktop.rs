// SPDX-License-Identifier: Apache-2.0
//! This PC's screen and input. Input goes through `SendInput`, so it reaches only windows at
//! the helper's integrity level: not UAC prompts or apps run as administrator (see docs/WINDOWS.md).
//!
//! Video isn't here yet (milestone 3: Windows Graphics Capture → Media Foundation H.264).

use open0_host::{Desktop, NoVideo, Video, VideoOut};
use open0_proto::keymap::{self, ScanCode};
use open0_proto::{DisplayInfo, InputEvent, MouseButton};
use std::collections::HashSet;
use std::sync::Mutex;
use windows::Win32::Foundation::POINT;
use windows::Win32::UI::HiDpi::GetDpiForSystem;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::{
    GetCursorPos, GetSystemMetrics, SM_CXSCREEN, SM_CXVIRTUALSCREEN, SM_CYSCREEN, SM_CYVIRTUALSCREEN,
    SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
};

#[derive(Default)]
struct Held {
    keys: HashSet<(u16, bool)>,
    buttons: HashSet<u8>, // 0 left, 1 right, 2 middle
    /// Scroll left over from whole wheel units.
    wheel: (f64, f64),
}

#[derive(Default)]
pub struct WinDesktop {
    held: Mutex<Held>,
}

/// Wheel units per point of scrolling: 120 (one notch) is about 40 points of a Mac trackpad.
const WHEEL_PER_POINT: f64 = 3.0;

fn primary_size() -> (i32, i32) {
    unsafe { (GetSystemMetrics(SM_CXSCREEN).max(1), GetSystemMetrics(SM_CYSCREEN).max(1)) }
}

fn send(inputs: &[INPUT]) {
    unsafe {
        SendInput(inputs, std::mem::size_of::<INPUT>() as i32);
    }
}

fn mouse(flags: MOUSE_EVENT_FLAGS, dx: i32, dy: i32, data: i32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT { dx, dy, mouseData: data as u32, dwFlags: flags, time: 0, dwExtraInfo: 0 },
        },
    }
}

fn key(vk: u16, scan: u16, flags: KEYBD_EVENT_FLAGS) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 },
        },
    }
}

fn scan_input(s: ScanCode, down: bool) -> INPUT {
    let mut flags = KEYEVENTF_SCANCODE;
    if s.extended {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    if !down {
        flags |= KEYEVENTF_KEYUP;
    }
    key(0, s.code, flags)
}

/// Moves the pointer to a pixel on the primary display (whose top left is 0,0 on the virtual desktop).
fn move_to(px: f64, py: f64) {
    unsafe {
        let (vx, vy) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
        let (vw, vh) = (GetSystemMetrics(SM_CXVIRTUALSCREEN).max(2), GetSystemMetrics(SM_CYVIRTUALSCREEN).max(2));
        let nx = ((px - vx as f64) * 65535.0 / (vw - 1) as f64).round() as i32;
        let ny = ((py - vy as f64) * 65535.0 / (vh - 1) as f64).round() as i32;
        send(&[mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, nx, ny, 0)]);
    }
}

fn button_flags(b: u8, down: bool) -> MOUSE_EVENT_FLAGS {
    match (b, down) {
        (0, true) => MOUSEEVENTF_LEFTDOWN,
        (0, false) => MOUSEEVENTF_LEFTUP,
        (1, true) => MOUSEEVENTF_RIGHTDOWN,
        (1, false) => MOUSEEVENTF_RIGHTUP,
        (_, true) => MOUSEEVENTF_MIDDLEDOWN,
        (_, false) => MOUSEEVENTF_MIDDLEUP,
    }
}

impl Desktop for WinDesktop {
    fn displays(&self) -> Vec<DisplayInfo> {
        let (w, h) = primary_size();
        vec![DisplayInfo { id: 1, name: "Display".into(), pixel_width: w as i64, pixel_height: h as i64 }]
    }

    fn input(&self, event: &InputEvent, command_as_control: bool) {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        match *event {
            InputEvent::PointerMove { x, y } => {
                let (w, h) = primary_size();
                move_to(x.clamp(0.0, 1.0) * (w - 1) as f64, y.clamp(0.0, 1.0) * (h - 1) as f64);
            }
            InputEvent::PointerDelta { dx, dy } => {
                // Points to pixels at the system scale, from where the pointer is now.
                let scale = unsafe { GetDpiForSystem() } as f64 / 96.0;
                let mut p = POINT::default();
                unsafe {
                    let _ = GetCursorPos(&mut p);
                }
                move_to(p.x as f64 + dx * scale, p.y as f64 + dy * scale);
            }
            InputEvent::Button { button, down, .. } => {
                // Windows counts double clicks itself, from timing.
                let b = match button {
                    MouseButton::Left => 0,
                    MouseButton::Right => 1,
                    MouseButton::Middle => 2,
                };
                if down {
                    held.buttons.insert(b);
                } else {
                    held.buttons.remove(&b);
                }
                send(&[mouse(button_flags(b, down), 0, 0, 0)]);
            }
            InputEvent::Scroll { dx, dy, .. } => {
                // Fingers down (dy > 0) reveals what's above: wheel up, which is positive.
                // Fingers right reveals what's on the left: horizontal wheel negative.
                held.wheel.0 += -dx * WHEEL_PER_POINT;
                held.wheel.1 += dy * WHEEL_PER_POINT;
                let (h, v) = (held.wheel.0.trunc(), held.wheel.1.trunc());
                held.wheel.0 -= h;
                held.wheel.1 -= v;
                let mut inputs = Vec::new();
                if v != 0.0 {
                    inputs.push(mouse(MOUSEEVENTF_WHEEL, 0, 0, v as i32));
                }
                if h != 0.0 {
                    inputs.push(mouse(MOUSEEVENTF_HWHEEL, 0, 0, h as i32));
                }
                send(&inputs);
            }
            InputEvent::Key { hid_usage, down } => {
                let Some(s) = keymap::scan_code(hid_usage, command_as_control) else { return };
                if down {
                    held.keys.insert((s.code, s.extended));
                } else {
                    held.keys.remove(&(s.code, s.extended));
                }
                send(&[scan_input(s, down)]);
            }
            InputEvent::Text { ref text } => {
                let mut inputs = Vec::new();
                for unit in text.encode_utf16().take(4096) {
                    inputs.push(key(0, unit, KEYEVENTF_UNICODE));
                    inputs.push(key(0, unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
                }
                send(&inputs);
            }
            InputEvent::ReleaseAll {} => {
                let mut inputs: Vec<INPUT> =
                    held.keys.drain().map(|(code, extended)| scan_input(ScanCode { code, extended }, false)).collect();
                inputs.extend(held.buttons.drain().map(|b| mouse(button_flags(b, false), 0, 0, 0)));
                held.wheel = (0.0, 0.0);
                send(&inputs);
            }
        }
    }

    fn start_video(&self, _out: VideoOut) -> Box<dyn Video> {
        // Milestone 3. Clients show a blank picture until then.
        Box::new(NoVideo)
    }
}

/// Real input on this PC's desktop. Ignored by default because it moves the pointer and presses
/// keys; CI runs it on the Windows runner, whose session has a desktop.
#[cfg(test)]
mod tests {
    use super::*;
    use open0_proto::keymap::hid;

    fn cursor() -> (i32, i32) {
        let mut p = POINT::default();
        unsafe {
            let _ = GetCursorPos(&mut p);
        }
        (p.x, p.y)
    }

    fn is_down(vk: VIRTUAL_KEY) -> bool {
        unsafe { GetAsyncKeyState(vk.0 as i32) as u16 & 0x8000 != 0 }
    }

    #[test]
    #[ignore]
    fn input_reaches_the_desktop() {
        let d = WinDesktop::default();
        let (w, h) = primary_size();
        eprintln!("primary display {w}x{h}");

        d.input(&InputEvent::PointerMove { x: 0.25, y: 0.5 }, true);
        let (x, y) = cursor();
        let (ex, ey) = (((w - 1) as f64 * 0.25).round() as i32, ((h - 1) as f64 * 0.5).round() as i32);
        assert!((x - ex).abs() <= 1 && (y - ey).abs() <= 1, "pointer at {x},{y}, expected {ex},{ey}");

        d.input(&InputEvent::PointerDelta { dx: 10.0, dy: 0.0 }, true);
        let (x2, y2) = cursor();
        assert!(x2 > x && (y2 - y).abs() <= 1, "delta moved the pointer to {x2},{y2} from {x},{y}");

        // Command is Ctrl by default.
        d.input(&InputEvent::Key { hid_usage: hid::LEFT_GUI, down: true }, true);
        assert!(is_down(VK_CONTROL), "Command should hold Ctrl");
        d.input(&InputEvent::Key { hid_usage: 0x04, down: true }, true); // a
        assert!(is_down(VK_A), "a should be down");
        d.input(&InputEvent::ReleaseAll {}, true);
        assert!(!is_down(VK_CONTROL) && !is_down(VK_A), "releaseAll should lift every key");

        // Shift alone has no effect on whatever window has focus.
        d.input(&InputEvent::Key { hid_usage: hid::LEFT_SHIFT, down: true }, false);
        assert!(is_down(VK_SHIFT));
        d.input(&InputEvent::Key { hid_usage: hid::LEFT_SHIFT, down: false }, false);
        assert!(!is_down(VK_SHIFT));
    }
}
