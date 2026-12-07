// SPDX-License-Identifier: Apache-2.0
// Key names an AI writes ("cmd+shift+t", "return", "escape") as HID usages for InputInjector.
// Single characters go through the Mac's current keyboard layout, so cmd+w closes a window on AZERTY too.

import Foundation
import PortholeCore

enum AIKeys {
    struct Combo: Equatable {
        var modifiers: [UInt16]
        var key: UInt16
    }

    enum Failure: Error, Equatable { case empty, unknown(String), tooMany }

    static let modifiers: [String: UInt16] = [
        "cmd": 0xE3, "command": 0xE3, "meta": 0xE3, "super": 0xE3,
        "shift": 0xE1,
        "option": 0xE2, "opt": 0xE2, "alt": 0xE2,
        "ctrl": 0xE0, "control": 0xE0,
    ]

    static let named: [String: UInt16] = {
        var t: [String: UInt16] = [
            "return": 0x28, "enter": 0x28, "escape": 0x29, "esc": 0x29, "backspace": 0x2A, "delete": 0x2A,
            "tab": 0x2B, "space": 0x2C, "forwarddelete": 0x4C, "home": 0x4A, "end": 0x4D,
            "pageup": 0x4B, "pagedown": 0x4E, "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52,
            "help": 0x49, "capslock": 0x39,
        ]
        for i in 1...12 { t["f\(i)"] = UInt16(0x3A + i - 1) }
        for i in 13...15 { t["f\(i)"] = UInt16(0x68 + i - 13) }
        return t
    }()

    /// US positions, for when the layout has no key for a character.
    static let usCharacters: [Character: UInt16] = {
        var t: [Character: UInt16] = [:]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { t[c] = UInt16(0x04 + i) }
        for (i, c) in "1234567890".enumerated() { t[c] = UInt16(0x1E + i) }
        for (c, u) in zip("-=[]\\;'`,./", [0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38] as [UInt16]) { t[c] = u }
        return t
    }()

    /// "cmd+shift+t" → modifiers and a key. `layout` maps a character to its key on this Mac.
    static func parse(_ text: String, layout: (Character) -> UInt16? = { _ in nil }) throws -> Combo {
        let parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // "cmd++" means Command and the plus key.
        var names = parts
        if text.hasSuffix("++") { names = Array(parts.dropLast(2)) + ["+"] }
        guard !names.isEmpty, names.count <= 5 else { throw names.isEmpty ? Failure.empty : Failure.tooMany }
        guard let last = names.last, !last.isEmpty else { throw Failure.empty }
        var mods: [UInt16] = []
        for name in names.dropLast() {
            guard let m = modifiers[name] else { throw Failure.unknown(name) }
            if !mods.contains(m) { mods.append(m) }
        }
        if let m = modifiers[last], names.count == 1 { return Combo(modifiers: [], key: m) }
        if let k = named[last] { return Combo(modifiers: mods, key: k) }
        if last.count == 1, let c = last.first, let k = layout(c) ?? usCharacters[c] { return Combo(modifiers: mods, key: k) }
        throw Failure.unknown(last)
    }

    /// The key that types `c` on this Mac's layout without Shift or Option, as a HID usage.
    static func layoutKey(_ table: [Character: KeyStrokes.Stroke]) -> (Character) -> UInt16? {
        { c in
            guard let s = table[c], !s.shift, !s.option else { return nil }
            return KeyMap.hidUsage(forMacKeyCode: UInt16(s.code))
        }
    }

    static func events(_ combo: Combo) -> [InputEvent] {
        combo.modifiers.map { .key(hidUsage: $0, down: true) }
            + [.key(hidUsage: combo.key, down: true), .key(hidUsage: combo.key, down: false)]
            + combo.modifiers.reversed().map { .key(hidUsage: $0, down: false) }
    }
}
