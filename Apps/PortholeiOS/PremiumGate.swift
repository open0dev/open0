// SPDX-License-Identifier: Apache-2.0
// Premium options stay in view for everyone, with a badge (PremiumBadge.swift has the look). Without Premium the
// option is grayed and opens the paywall when tapped; with it, the badge turns green and the option just works.
// Builds from source have everything and show no badges: there is nothing to buy, so a badge would only say
// "this costs money" about something that doesn't. That is `Premium.required`, the same switch as the paywall.

import SwiftUI

extension Premium {
    /// What the badge should show: nil for no badge (builds from source), else whether it is included.
    var badge: Bool? { required ? unlocked : nil }
}

/// The badge, shown only where Premium is sold. `unlocked` overrides Premium's own answer (iCloud sync stays on
/// without it once on).
struct PremiumTag: View {
    var unlocked: Bool? = nil
    var compact = false
    @ObservedObject private var premium = Premium.shared

    var body: some View {
        if premium.required { PremiumBadge(unlocked: unlocked ?? premium.unlocked, compact: compact) }
    }
}

extension View {
    /// A Premium-only option. Locked (by default: no Premium), it is grayed, and a tap or VoiceOver's activate opens
    /// the paywall instead of the option. Never `.disabled`, which couldn't be tapped. `open` replaces the paywall
    /// sheet this adds, for places that must close something first (a popover).
    func premiumGate(_ reason: PaywallReason, locked: Bool? = nil, open: (() -> Void)? = nil) -> some View {
        modifier(PremiumGate(reason: reason, locked: locked, open: open))
    }
}

extension Binding<Bool> {
    /// A switch for a Premium option: shown off, and left alone, while it is locked.
    func premium(_ unlocked: Bool) -> Binding<Bool> { unlocked ? self : .constant(false) }
}

private struct PremiumGate: ViewModifier {
    let reason: PaywallReason
    let locked: Bool?
    let open: (() -> Void)?
    @ObservedObject private var premium = Premium.shared
    @State private var showing = false

    func body(content: Content) -> some View {
        if locked ?? !premium.unlocked {
            content
                .foregroundStyle(PremiumBadge.lockedStyle)
                .tint(.gray)
                .allowsHitTesting(false)
                .overlay { Color.clear.contentShape(Rectangle()).onTapGesture(perform: show) }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(String(localized: "Needs Open0 Premium."))
                .accessibilityAction { show() }
                .sheet(isPresented: $showing) { PaywallView(reason: reason) }
        } else {
            content
        }
    }

    private func show() {
        if let open { open() } else { showing = true }
    }
}
