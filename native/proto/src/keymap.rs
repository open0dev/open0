// SPDX-License-Identifier: Apache-2.0
//! USB HID usages (page 7), which clients send, to PC scan codes (set 1), which `SendInput`
//! takes with `KEYEVENTF_SCANCODE`. Scan codes are physical keys, so Windows applies the
//! PC's own keyboard layout, the way the Mac host applies the Mac's.
//!
//! Linux takes evdev key codes (`KEY_*` in `linux/input-event-codes.h`), which X11 and Wayland
//! offset by 8. They were numbered after set 1, so most are the scan code itself (`evdev_code`).

/// A key to press on the PC.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ScanCode {
    pub code: u16,
    /// Needs `KEYEVENTF_EXTENDEDKEY` (the E0 prefix).
    pub extended: bool,
}

pub mod hid {
    pub const LEFT_CONTROL: u16 = 0xE0;
    pub const LEFT_SHIFT: u16 = 0xE1;
    pub const LEFT_ALT: u16 = 0xE2;
    pub const LEFT_GUI: u16 = 0xE3;
    pub const RIGHT_CONTROL: u16 = 0xE4;
    pub const RIGHT_SHIFT: u16 = 0xE5;
    pub const RIGHT_ALT: u16 = 0xE6;
    pub const RIGHT_GUI: u16 = 0xE7;
}

const fn n(code: u16) -> Option<ScanCode> {
    Some(ScanCode { code, extended: false })
}
const fn e(code: u16) -> Option<ScanCode> {
    Some(ScanCode { code, extended: true })
}

/// `command_as_control`: people coming from a Mac press Command for copy, paste and the
/// rest, so Command (GUI) types Ctrl. When off, it is the Windows key.
pub fn scan_code(usage: u16, command_as_control: bool) -> Option<ScanCode> {
    const LETTERS: [u16; 26] = [
        0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, // a–m
        0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C, // n–z
    ];
    match usage {
        0x04..=0x1D => n(LETTERS[(usage - 0x04) as usize]),
        0x1E..=0x27 => n(0x02 + (usage - 0x1E)), // 1–9, 0
        0x28 => n(0x1C),                         // Return
        0x29 => n(0x01),                         // Escape
        0x2A => n(0x0E),                         // Backspace
        0x2B => n(0x0F),                         // Tab
        0x2C => n(0x39),                         // Space
        0x2D => n(0x0C),                         // -
        0x2E => n(0x0D),                         // =
        0x2F => n(0x1A),                         // [
        0x30 => n(0x1B),                         // ]
        0x31 | 0x32 => n(0x2B),                  // \ and non-US #
        0x33 => n(0x27),                         // ;
        0x34 => n(0x28),                         // '
        0x35 => n(0x29),                         // `
        0x36 => n(0x33),                         // ,
        0x37 => n(0x34),                         // .
        0x38 => n(0x35),                         // /
        0x39 => n(0x3A),                         // Caps Lock
        0x3A..=0x43 => n(0x3B + (usage - 0x3A)), // F1–F10
        0x44 => n(0x57),                         // F11
        0x45 => n(0x58),                         // F12
        0x46 => e(0x37),                         // Print Screen
        0x47 => n(0x46),                         // Scroll Lock
        0x49 => e(0x52),                         // Insert (Help on a Mac keyboard)
        0x4A => e(0x47),                         // Home
        0x4B => e(0x49),                         // Page Up
        0x4C => e(0x53),                         // Delete forward
        0x4D => e(0x4F),                         // End
        0x4E => e(0x51),                         // Page Down
        0x4F => e(0x4D),                         // Right
        0x50 => e(0x4B),                         // Left
        0x51 => e(0x50),                         // Down
        0x52 => e(0x48),                         // Up
        0x53 => e(0x45),                         // Num Lock (Clear)
        0x54 => e(0x35),                         // Keypad /
        0x55 => n(0x37),                         // Keypad *
        0x56 => n(0x4A),                         // Keypad -
        0x57 => n(0x4E),                         // Keypad +
        0x58 => e(0x1C),                         // Keypad Enter
        0x59 => n(0x4F),                         // Keypad 1
        0x5A => n(0x50),
        0x5B => n(0x51),
        0x5C => n(0x4B),
        0x5D => n(0x4C),
        0x5E => n(0x4D),
        0x5F => n(0x47),
        0x60 => n(0x48),
        0x61 => n(0x49),                         // Keypad 9
        0x62 => n(0x52),                         // Keypad 0
        0x63 => n(0x53),                         // Keypad .
        0x64 => n(0x56),                         // non-US \ (ISO key next to left Shift)
        0x65 => e(0x5D),                         // Application (menu)
        0x67 => n(0x59),                         // Keypad =
        0x68..=0x6E => n(0x64 + (usage - 0x68)), // F13–F19
        0x6F..=0x72 => n(0x6B + (usage - 0x6F)), // F20–F23
        0x73 => n(0x76),                         // F24
        0x7F => e(0x20),                         // Mute
        0x80 => e(0x30),                         // Volume up
        0x81 => e(0x2E),                         // Volume down
        0x87 => n(0x73),                         // International1 (Ro)
        0x88 => n(0x70),                         // Katakana/Hiragana
        0x89 => n(0x7D),                         // Yen
        0x8A => n(0x79),                         // Henkan
        0x8B => n(0x7B),                         // Muhenkan
        hid::LEFT_CONTROL => n(0x1D),
        hid::LEFT_SHIFT => n(0x2A),
        hid::LEFT_ALT => n(0x38),
        hid::LEFT_GUI if command_as_control => n(0x1D),
        hid::LEFT_GUI => e(0x5B),
        hid::RIGHT_CONTROL => e(0x1D),
        hid::RIGHT_SHIFT => n(0x36),
        hid::RIGHT_ALT => e(0x38),
        hid::RIGHT_GUI if command_as_control => e(0x1D),
        hid::RIGHT_GUI => e(0x5C),
        _ => None,
    }
}

/// The evdev key code (`KEY_*`) for a HID usage, for XTest, the RemoteDesktop portal and
/// virtual keyboards on Linux. Physical keys, like scan codes: the computer's layout applies.
pub fn evdev_code(usage: u16, command_as_control: bool) -> Option<u16> {
    let s = scan_code(usage, command_as_control)?;
    let code = match (s.extended, s.code) {
        (false, 0x01..=0x58) => s.code,
        (false, 0x59) => 117,                         // KEY_KPEQUAL
        (false, c @ 0x64..=0x6E) => 183 + (c - 0x64), // KEY_F13–F23
        (false, 0x76) => 194,                         // KEY_F24
        (false, 0x73) => 89,                          // KEY_RO
        (false, 0x70) => 93,                          // KEY_KATAKANAHIRAGANA
        (false, 0x7D) => 124,                         // KEY_YEN
        (false, 0x79) => 92,                          // KEY_HENKAN
        (false, 0x7B) => 94,                          // KEY_MUHENKAN
        (true, 0x1C) => 96,                           // KEY_KPENTER
        (true, 0x1D) => 97,                           // KEY_RIGHTCTRL
        (true, 0x35) => 98,                           // KEY_KPSLASH
        (true, 0x37) => 99,                           // KEY_SYSRQ
        (true, 0x38) => 100,                          // KEY_RIGHTALT
        (true, 0x47) => 102,                          // KEY_HOME
        (true, 0x48) => 103,                          // KEY_UP
        (true, 0x49) => 104,                          // KEY_PAGEUP
        (true, 0x4B) => 105,                          // KEY_LEFT
        (true, 0x4D) => 106,                          // KEY_RIGHT
        (true, 0x4F) => 107,                          // KEY_END
        (true, 0x50) => 108,                          // KEY_DOWN
        (true, 0x51) => 109,                          // KEY_PAGEDOWN
        (true, 0x52) => 110,                          // KEY_INSERT
        (true, 0x53) => 111,                          // KEY_DELETE
        (true, 0x45) => 69,                           // KEY_NUMLOCK
        (true, 0x20) => 113,                          // KEY_MUTE
        (true, 0x2E) => 114,                          // KEY_VOLUMEDOWN
        (true, 0x30) => 115,                          // KEY_VOLUMEUP
        (true, 0x5B) => 125,                          // KEY_LEFTMETA
        (true, 0x5C) => 126,                          // KEY_RIGHTMETA
        (true, 0x5D) => 127,                          // KEY_COMPOSE
        _ => return None,
    };
    Some(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn evdev_codes() {
        assert_eq!(evdev_code(0x04, true), Some(30)); // KEY_A
        assert_eq!(evdev_code(0x28, true), Some(28)); // KEY_ENTER
        assert_eq!(evdev_code(0x52, true), Some(103)); // KEY_UP
        assert_eq!(evdev_code(0x4C, true), Some(111)); // KEY_DELETE
        assert_eq!(evdev_code(0x45, true), Some(88)); // KEY_F12
        assert_eq!(evdev_code(0x68, true), Some(183)); // KEY_F13
        assert_eq!(evdev_code(0x73, true), Some(194)); // KEY_F24
        assert_eq!(evdev_code(hid::LEFT_GUI, true), Some(29)); // Command → KEY_LEFTCTRL
        assert_eq!(evdev_code(hid::LEFT_GUI, false), Some(125)); // KEY_LEFTMETA
        assert_eq!(evdev_code(hid::RIGHT_ALT, true), Some(100)); // KEY_RIGHTALT
                                                                 // Every usage with a scan code has an evdev code too.
        for u in 0..=0xFFu16 {
            assert_eq!(scan_code(u, false).is_some(), evdev_code(u, false).is_some(), "usage {u:#x}");
        }
    }

    #[test]
    fn letters_digits_and_arrows() {
        assert_eq!(scan_code(0x04, true), n(0x1E)); // a
        assert_eq!(scan_code(0x1D, true), n(0x2C)); // z
        assert_eq!(scan_code(0x19, true), n(0x2F)); // v
        assert_eq!(scan_code(0x1E, true), n(0x02)); // 1
        assert_eq!(scan_code(0x27, true), n(0x0B)); // 0
        assert_eq!(scan_code(0x52, true), e(0x48)); // up
        assert_eq!(scan_code(0x45, true), n(0x58)); // F12
        assert_eq!(scan_code(0x73, true), n(0x76)); // F24
    }

    #[test]
    fn command_is_control_unless_turned_off() {
        assert_eq!(scan_code(hid::LEFT_GUI, true), scan_code(hid::LEFT_CONTROL, true));
        assert_eq!(scan_code(hid::LEFT_GUI, false), e(0x5B));
        assert_eq!(scan_code(hid::RIGHT_GUI, true), scan_code(hid::RIGHT_CONTROL, true));
    }

    #[test]
    fn unknown_usages_are_ignored() {
        assert_eq!(scan_code(0x00, true), None);
        assert_eq!(scan_code(0x48, true), None); // Pause needs a special sequence
        assert_eq!(scan_code(0xFFFF, true), None);
    }

    #[test]
    fn no_two_usages_share_a_key_except_known_pairs() {
        let mut seen = std::collections::HashMap::new();
        for u in 0..=0xFFu16 {
            if let Some(s) = scan_code(u, false) {
                if let Some(prev) = seen.insert((s.code, s.extended), u) {
                    // \ and non-US # are the same key; keypad digits share codes with nothing else.
                    assert_eq!((prev, u), (0x31, 0x32), "usage {u:#x} repeats {prev:#x}");
                }
            }
        }
    }
}
