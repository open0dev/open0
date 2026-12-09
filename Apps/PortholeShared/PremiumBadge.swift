// SPDX-License-Identifier: Apache-2.0
// How a Premium option looks, in one place: a small gold crown next to it while it's locked. Once someone has
// Premium the crown goes away, so their screens stay clean. Change the style here and every badge follows.
// Which options carry it, and what tapping a locked one does, is the iOS app's `premiumGate` (PremiumGate.swift).

import SwiftUI

struct PremiumBadge: View {
    /// True when this person has Premium (or kept the option without it): no crown.
    let unlocked: Bool
    /// A little smaller, for tight spots such as a compact row's buttons.
    var compact = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if !unlocked {
            Image(systemName: "crown.fill")
                .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .foregroundStyle(Self.gold(scheme, contrast))
                .padding(.horizontal, 2)
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.spoken(false))
        }
    }

    /// What VoiceOver says for the badge, and what rows that hide it say instead.
    static func spoken(_ unlocked: Bool) -> String {
        unlocked ? String(localized: "Premium, included") : String(localized: "Premium")
    }

    /// For menus, which can't show the capsule: a subtitle under the item.
    static func menuLine(_ unlocked: Bool) -> String { spoken(unlocked) }

    /// Honey to amber, like the crown people picked. Darker in light mode and with more contrast, so it stays clear.
    private static func gold(_ scheme: ColorScheme, _ contrast: ColorSchemeContrast) -> LinearGradient {
        let more = contrast == .increased
        let top = scheme == .dark ? Color(red: 1.0, green: 0.82, blue: 0.36) : Color(red: 0.96, green: 0.70, blue: 0.13)
        let bottom = scheme == .dark ? Color(red: 0.98, green: 0.65, blue: 0.18)
                                     : Color(red: more ? 0.62 : 0.80, green: more ? 0.36 : 0.46, blue: 0.02)
        return LinearGradient(colors: [more ? bottom : top, bottom], startPoint: .top, endPoint: .bottom)
    }

    /// How a locked option's own text and icon look: grayed, but still there to tap.
    static let lockedStyle = HierarchicalShapeStyle.secondary
}
