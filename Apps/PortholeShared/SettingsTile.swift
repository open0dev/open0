// SPDX-License-Identifier: Apache-2.0
// The coloured symbol tiles in Settings lists, as in System Settings and the Settings app.

import SwiftUI

struct SettingsTile: View {
    let symbol: String
    let color: Color

    #if os(macOS)
    private let size: CGFloat = 22, radius: CGFloat = 6, glyph: CGFloat = 12
    #else
    private let size: CGFloat = 29, radius: CGFloat = 7, glyph: CGFloat = 15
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

    var body: some View {
        HStack(spacing: 12) {
            SettingsTile(symbol: symbol, color: color)
            Text(title)
            if let value {
                Spacer(minLength: 8)
                Text(verbatim: value).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
