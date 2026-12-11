// SPDX-License-Identifier: Apache-2.0
// The lower half of a half-folded iPhone Duo: a keyboard, with room for a trackpad below it.
// Keys are sent as physical keys, so the Mac's own keyboard layout applies.

import PortholeCore
import SwiftUI

struct LaptopDeck: View {
    let held: Set<UInt16>
    var platform: DeviceInfo.Platform = .mac
    let tap: (UInt16) -> Void
    let toggle: (UInt16) -> Void

    struct Key: Identifiable {
        let label: String
        let usage: UInt16
        var width: CGFloat = 1
        var modifier = false
        var id: UInt16 { usage }
    }

    /// ⌃ and ⌥ read ctrl and alt on a PC or Linux. ⌘ stays: they turn it into Control by default, for Mac habits.
    var rows: [[Key]] {
        platform == .mac ? Self.macRows : Self.macRows.map { row in
            row.map { k in
                switch k.usage {
                case KeyMap.HID.leftControl, KeyMap.HID.leftOption:
                    Key(label: k.usage == KeyMap.HID.leftControl ? platform.controlLabel : platform.optionLabel,
                        usage: k.usage, width: k.width, modifier: k.modifier)
                default: k
                }
            }
        }
    }

    static let macRows: [[Key]] = {
        func keys(_ s: String) -> [Key] {
            s.compactMap { c in InputSurfaceView.hidUsage(for: Character(c.lowercased())).map { Key(label: String(c), usage: $0) } }
        }
        typealias H = KeyMap.HID
        return [
            [Key(label: "`", usage: 0x35)] + keys("1234567890-=") + [Key(label: "⌫", usage: H.backspace, width: 1.5)],
            [Key(label: "⇥", usage: H.tab, width: 1.5)] + keys("QWERTYUIOP[]\\"),
            [Key(label: "esc", usage: H.escape, width: 1.75)] + keys("ASDFGHJKL;'") + [Key(label: "⏎", usage: H.returnKey, width: 1.75)],
            [Key(label: "⇧", usage: H.leftShift, width: 2.25, modifier: true)] + keys("ZXCVBNM,./") + [Key(label: "↑", usage: H.up, width: 1.25)],
            [Key(label: "⌃", usage: H.leftControl, width: 1.25, modifier: true), Key(label: "⌥", usage: H.leftOption, width: 1.25, modifier: true),
             Key(label: "⌘", usage: H.leftCommand, width: 1.5, modifier: true), Key(label: "", usage: H.space, width: 6),
             Key(label: "←", usage: H.left), Key(label: "↓", usage: H.down), Key(label: "→", usage: H.right)],
        ]
    }()

    var body: some View {
        VStack(spacing: 5) {
            let all = rows
            ForEach(all.indices, id: \.self) { i in
                GeometryReader { g in
                    let row = all[i]
                    let unit = (g.size.width - 5 * CGFloat(row.count - 1)) / row.reduce(0) { $0 + $1.width }
                    HStack(spacing: 5) {
                        ForEach(row) { key in
                            DeckKey(key: key, on: held.contains(key.usage)) { key.modifier ? toggle(key.usage) : tap(key.usage) }
                                .frame(width: max(unit * key.width, 1))
                        }
                    }
                }
                .frame(height: 42)
            }
        }
        .padding(.horizontal, 8)
    }
}

struct DeckKey: View {
    let key: LaptopDeck.Key
    let on: Bool
    let press: () -> Void

    static func name(of label: String) -> String {
        let names: [String: String] = ["": String(localized: "Space"), "⌫": String(localized: "Delete"), "⇥": String(localized: "Tab"),
            "⏎": String(localized: "Return"), "⇧": String(localized: "Shift"), "⌃": String(localized: "Control"),
            "⌥": String(localized: "Option"), "⌘": String(localized: "Command"), "↑": String(localized: "Up arrow"),
            "↓": String(localized: "Down arrow"), "←": String(localized: "Left arrow"), "→": String(localized: "Right arrow"),
            "esc": String(localized: "Escape"), "tab": String(localized: "Tab")]
        return names[label] ?? label
    }

    var body: some View {
        Button(action: press) {
            Text(key.label)
                .font(.callout.weight(.medium))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .chromeFill(on, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(key.modifier ? .disabled : .enabled)
        .foregroundStyle(.white)
        .accessibilityLabel(Self.name(of: key.label))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension View {
    /// Nil = this device has no hinge.
    @ViewBuilder
    func onHalfFold(_ action: @escaping (Bool?) -> Void) -> some View {
        #if compiler(>=6.4.2)
        if #available(iOS 27.1, *) {
            onHingeChange { _, now in action(now.hinge.map { $0.status == .partiallyOpen }) }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
