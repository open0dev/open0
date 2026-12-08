// SPDX-License-Identifier: Apache-2.0
// How a Premium option looks, in one place: a small capsule next to it. Locked: gray, with a lock. Included: brand
// green, with a check, so people with Premium see what it gives them. Change the style here and every badge follows.
// Which options carry it, and what tapping a locked one does, is the iOS app's `premiumGate` (PremiumGate.swift).

import SwiftUI

struct PremiumBadge: View {
    /// True when this person has Premium (or kept the option without it): green with a check.
    let unlocked: Bool
    /// Icon only, for tight spots such as a compact row's buttons. VoiceOver still says the words.
    var compact = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: unlocked ? "checkmark" : "lock.fill").imageScale(.small)
            if !compact { Text("Premium") }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(Self.text(unlocked, scheme, contrast))
        .padding(.horizontal, compact ? 4 : 6)
        .padding(.vertical, 2)
        .background(Self.fill(unlocked, scheme, contrast), in: Capsule())
        .overlay { if contrast == .increased { Capsule().strokeBorder(Self.text(unlocked, scheme, contrast), lineWidth: 1) } }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(unlocked))
    }

    /// What VoiceOver says for the badge, and what rows that hide it say instead.
    static func spoken(_ unlocked: Bool) -> String {
        unlocked ? String(localized: "Premium, included") : String(localized: "Premium")
    }

    /// For menus, which can't show the capsule: a subtitle under the item.
    static func menuLine(_ unlocked: Bool) -> String { spoken(unlocked) }

    /// Brand green (the AccentColor asset's green), whatever accent the person picked: Premium is the same everywhere.
    private static func text(_ unlocked: Bool, _ scheme: ColorScheme, _ contrast: ColorSchemeContrast) -> Color {
        let more = contrast == .increased
        if !unlocked { return more ? .primary : .secondary }
        return scheme == .dark ? Color(red: 0.45, green: more ? 0.95 : 0.86, blue: 0.64)    // on dark, 4.5:1 or more
                               : Color(red: 0, green: more ? 0.30 : 0.38, blue: more ? 0.20 : 0.25)
    }

    private static func fill(_ unlocked: Bool, _ scheme: ColorScheme, _ contrast: ColorSchemeContrast) -> Color {
        if !unlocked { return Color.gray.opacity(scheme == .dark ? 0.32 : 0.16) }
        return Color(red: 0.07, green: 0.52, blue: 0.35).opacity(scheme == .dark ? 0.28 : 0.14)
    }

    /// How a locked option's own text and icon look: grayed, but still there to tap.
    static let lockedStyle = HierarchicalShapeStyle.secondary
}
