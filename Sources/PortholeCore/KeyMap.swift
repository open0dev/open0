// SPDX-License-Identifier: Apache-2.0
// USB HID usage (keyboard page 0x07) -> macOS virtual key code (kVK_*).
//
// The client sends physical keys; the Mac applies its own keyboard layout, so
// US, Hebrew, ISO and other layouts behave exactly like a local keyboard.

public enum KeyMap {
    public static func macKeyCode(forHIDUsage usage: UInt16) -> UInt16? {
        table[usage]
    }

    /// The reverse, for a Mac that controls another Mac.
    public static func hidUsage(forMacKeyCode code: UInt16) -> UInt16? { reverse[code] }
    private static let reverse = Dictionary(table.map { ($1, $0) }, uniquingKeysWith: min)

    public static func isModifier(hidUsage: UInt16) -> Bool {
        (0xE0...0xE7).contains(hidUsage)
    }

    // HID usages for common keys, for clients that synthesize keys (toolbar).
    public enum HID {
        public static let returnKey: UInt16 = 0x28
        public static let escape: UInt16 = 0x29
        public static let backspace: UInt16 = 0x2A
        public static let tab: UInt16 = 0x2B
        public static let space: UInt16 = 0x2C
        public static let right: UInt16 = 0x4F
        public static let left: UInt16 = 0x50
        public static let down: UInt16 = 0x51
        public static let up: UInt16 = 0x52
        public static let leftControl: UInt16 = 0xE0
        public static let leftShift: UInt16 = 0xE1
        public static let leftOption: UInt16 = 0xE2
        public static let leftCommand: UInt16 = 0xE3
        public static let f1: UInt16 = 0x3A
        public static let f2: UInt16 = 0x3B
    }

    /// Arrow keys (mac codes). A real keyboard sends them with the Fn and keypad flags,
    /// and macOS shortcuts such as Control-Up (Mission Control) only match with those.
    public static func isArrow(macKeyCode code: UInt16) -> Bool {
        (0x7B...0x7E).contains(code)
    }

    /// Keys a real keyboard sends with the Fn flag: arrows, Home, End, Page Up/Down,
    /// Forward Delete, Help and F1–F15.
    public static func carriesFnFlag(macKeyCode code: UInt16) -> Bool {
        isArrow(macKeyCode: code) || fnKeys.contains(code)
    }
    private static let fnKeys: Set<UInt16> = [
        0x72, 0x73, 0x74, 0x75, 0x77, 0x79,                                     // Help Home PgUp FwdDel End PgDn
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, // F1–F12
        0x69, 0x6B, 0x71,                                                       // F13–F15
    ]

    static let table: [UInt16: UInt16] = [
        // Letters a–z
        0x04: 0x00, 0x05: 0x0B, 0x06: 0x08, 0x07: 0x02, 0x08: 0x0E, 0x09: 0x03,
        0x0A: 0x05, 0x0B: 0x04, 0x0C: 0x22, 0x0D: 0x26, 0x0E: 0x28, 0x0F: 0x25,
        0x10: 0x2E, 0x11: 0x2D, 0x12: 0x1F, 0x13: 0x23, 0x14: 0x0C, 0x15: 0x0F,
        0x16: 0x01, 0x17: 0x11, 0x18: 0x20, 0x19: 0x09, 0x1A: 0x0D, 0x1B: 0x07,
        0x1C: 0x10, 0x1D: 0x06,
        // Digits 1–9, 0
        0x1E: 0x12, 0x1F: 0x13, 0x20: 0x14, 0x21: 0x15, 0x22: 0x17, 0x23: 0x16,
        0x24: 0x1A, 0x25: 0x1C, 0x26: 0x19, 0x27: 0x1D,
        // Return, Escape, Backspace, Tab, Space
        0x28: 0x24, 0x29: 0x35, 0x2A: 0x33, 0x2B: 0x30, 0x2C: 0x31,
        // - = [ ] \ (non-US #) ; ' ` , . /
        0x2D: 0x1B, 0x2E: 0x18, 0x2F: 0x21, 0x30: 0x1E, 0x31: 0x2A, 0x32: 0x2A,
        0x33: 0x29, 0x34: 0x27, 0x35: 0x32, 0x36: 0x2B, 0x37: 0x2F, 0x38: 0x2C,
        // Caps Lock
        0x39: 0x39,
        // F1–F12
        0x3A: 0x7A, 0x3B: 0x78, 0x3C: 0x63, 0x3D: 0x76, 0x3E: 0x60, 0x3F: 0x61,
        0x40: 0x62, 0x41: 0x64, 0x42: 0x65, 0x43: 0x6D, 0x44: 0x67, 0x45: 0x6F,
        // F13–F15
        0x68: 0x69, 0x69: 0x6B, 0x6A: 0x71,
        // Insert(Help), Home, Page Up, Forward Delete, End, Page Down
        0x49: 0x72, 0x4A: 0x73, 0x4B: 0x74, 0x4C: 0x75, 0x4D: 0x77, 0x4E: 0x79,
        // Arrows: Right, Left, Down, Up
        0x4F: 0x7C, 0x50: 0x7B, 0x51: 0x7D, 0x52: 0x7E,
        // Keypad: / * - + Enter 1-9 0 . =
        0x54: 0x4B, 0x55: 0x43, 0x56: 0x4E, 0x57: 0x45, 0x58: 0x4C,
        0x59: 0x53, 0x5A: 0x54, 0x5B: 0x55, 0x5C: 0x56, 0x5D: 0x57, 0x5E: 0x58,
        0x5F: 0x59, 0x60: 0x5B, 0x61: 0x5C, 0x62: 0x52, 0x63: 0x41, 0x67: 0x51,
        // ISO section key (non-US \ |)
        0x64: 0x0A,
        // Modifiers: LCtrl LShift LAlt LGUI RCtrl RShift RAlt RGUI
        0xE0: 0x3B, 0xE1: 0x38, 0xE2: 0x3A, 0xE3: 0x37,
        0xE4: 0x3E, 0xE5: 0x3C, 0xE6: 0x3D, 0xE7: 0x36,
    ]
}

/// System-wide shortcuts the session toolbars send, as plain key presses the host
/// already understands (so older hosts work too). Each one belongs to one system.
public enum SystemShortcut: String, CaseIterable, Sendable {
    /// Mac: every window and Space, Control-Up Arrow.
    case missionControl
    /// Mac: the front app's windows (App Exposé), Control-Down Arrow.
    case appWindows
    /// Windows: the Start menu, Control-Escape (the Windows key alone would type Control
    /// when the PC turns Command into Control, which it does by default).
    case start
    /// Windows: the window switcher that stays open, Control-Alt-Tab.
    case switchWindows
    /// Windows: Task Manager, Control-Shift-Escape.
    case taskManager
    /// Linux (GNOME and KDE): the overview or the app launcher, Alt-F1.
    case activities
    /// Linux (GNOME and KDE): run a command, Alt-F2.
    case runCommand

    public var platform: DeviceInfo.Platform {
        switch self {
        case .missionControl, .appWindows: .mac
        case .start, .switchWindows, .taskManager: .windows
        case .activities, .runCommand: .linux
        }
    }

    /// The ones that fit a computer. One whose system isn't known gets none.
    public static func available(on platform: DeviceInfo.Platform) -> [SystemShortcut] {
        allCases.filter { $0.platform == platform }
    }

    typealias H = KeyMap.HID
    private var keys: (modifiers: [UInt16], key: UInt16) {
        switch self {
        case .missionControl: ([H.leftControl], H.up)
        case .appWindows: ([H.leftControl], H.down)
        case .start: ([H.leftControl], H.escape)
        case .switchWindows: ([H.leftControl, H.leftOption], H.tab)
        case .taskManager: ([H.leftControl, H.leftShift], H.escape)
        case .activities: ([H.leftOption], H.f1)
        case .runCommand: ([H.leftOption], H.f2)
        }
    }

    public var events: [InputEvent] {
        let (modifiers, key) = keys
        return modifiers.map { .key(hidUsage: $0, down: true) }
            + [.key(hidUsage: key, down: true), .key(hidUsage: key, down: false)]
            + modifiers.reversed().map { .key(hidUsage: $0, down: false) }
    }
}
