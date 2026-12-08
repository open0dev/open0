// SPDX-License-Identifier: Apache-2.0
// The coloured symbol tiles in Settings lists, as in System Settings and the Settings app.

import SwiftUI

struct SettingsTile: View {
    let symbol: String
    let color: Color

    // Grow with the text next to them.
    #if os(macOS)
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 22
    @ScaledMetric(relativeTo: .body) private var radius: CGFloat = 6
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = 12
    #else
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 29
    @ScaledMetric(relativeTo: .body) private var radius: CGFloat = 7
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = 15
    #endif

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: glyph, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A settings row: tile, title, and an optional value on the right.
struct SettingsLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    let color: Color
    var value: String?
    /// A Premium badge after the title: false locked, true included, nil none.
    var premium: Bool? = nil

    var body: some View {
        HStack(spacing: 12) {
            SettingsTile(symbol: symbol, color: color)
            Text(title)
            if let premium { PremiumBadge(unlocked: premium) }
            if let value {
                Spacer(minLength: 8)
                Text(verbatim: value).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
