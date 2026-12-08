// SPDX-License-Identifier: Apache-2.0
// How the app looks: an accent color (`Theme`), a style that sets backgrounds, cards, status lights and
// session controls together (`AppStyle`), and Light, Dark or Automatic (`Look`).
// Stored keys and raw values never change: people keep the look they had.

import SwiftUI

// MARK: - Color math

/// An sRGB color as 0xRRGGBB, with the WCAG 2 contrast math the themes are checked against.
struct RGB: Equatable {
    var hex: Int

    init(_ hex: Int) { self.hex = hex & 0xFFFFFF }

    /// "1A2B3C" or "#1A2B3C".
    init?(string: String) {
        let s = string.hasPrefix("#") ? String(string.dropFirst()) : string
        guard s.count == 6, let v = Int(s, radix: 16) else { return nil }
        self.init(v)
    }

    init(r: Double, g: Double, b: Double) {
        func c(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        self.init(c(r) << 16 | c(g) << 8 | c(b))
    }

    var components: (r: Double, g: Double, b: Double) {
        (Double(hex >> 16 & 255) / 255, Double(hex >> 8 & 255) / 255, Double(hex & 255) / 255)
    }

    var string: String { String(format: "%06X", hex) }

    /// WCAG relative luminance.
    var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let c = components
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    func contrast(_ other: RGB) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static let white = RGB(0xFFFFFF)

    /// The same hue, darkened just enough for white text on it (WCAG AA, 4.5:1).
    var readableWithWhite: RGB {
        var c = self
        var f = 1.0
        while c.contrast(.white) < 4.5, f > 0 {
            f -= 0.02
            let o = components
            c = RGB(r: o.r * f, g: o.g * f, b: o.b * f)
        }
        return c
    }

    var color: Color { Color(red: components.r, green: components.g, blue: components.b) }

    /// A color that is `light` in light mode and `dark` in dark mode.
    static func pair(_ light: RGB, _ dark: RGB) -> Color {
        #if os(iOS)
        return Color(UIColor { t in
            let c = (t.userInterfaceStyle == .dark ? dark : light).components
            return UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
        })
        #elseif os(macOS)
        return Color(NSColor(name: nil) { a in
            let c = (a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light).components
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        })
        #else
        return dark.color
        #endif
    }

    static func pair(_ light: Int, _ dark: Int) -> Color { pair(RGB(light), RGB(dark)) }

    #if os(iOS)
    /// What a SwiftUI color is, in sRGB.
    init?(_ color: Color) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        self.init(r: Double(r), g: Double(g), b: Double(b))
    }
    #endif
}

// MARK: - Accent

/// The accent color: buttons, icons and selections. Every preset is dark enough for white text on it.
enum Theme: String, CaseIterable, Identifiable {
    case green, blue, purple, pink, orange, graphite
    case teal, indigo, red, amber
    /// Picked by the person; darkened if needed so white text stays readable.
    case custom
    var id: String { rawValue }
    var name: String {
        switch self {
        case .green: String(localized: "Green")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        case .orange: String(localized: "Orange")
        case .graphite: String(localized: "Graphite")
        case .teal: String(localized: "Teal")
        case .indigo: String(localized: "Indigo")
        case .red: String(localized: "Red")
        case .amber: String(localized: "Amber")
        case .custom: String(localized: "Custom")
        }
    }
    static let key = "appearance.theme"
    /// The custom color as "RRGGBB", as picked.
    static let customKey = "appearance.customAccent"
    static let defaultCustom = RGB(0x2F6FB0)

    /// The six the Mac app shows.
    static let classic: [Theme] = [.green, .blue, .purple, .pink, .orange, .graphite]
    static let presets: [Theme] = allCases.filter { $0 != .custom }

    static var current: Theme { Theme(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .green }
    static var customColor: RGB { RGB(string: UserDefaults.standard.string(forKey: customKey) ?? "") ?? defaultCustom }

    /// Light and dark mode colors. Green is the app's own (the AccentColor asset).
    var rgb: (light: RGB, dark: RGB) {
        switch self {
        case .green: (RGB(0x006B47), RGB(0x12855A))
        case .blue: (RGB(0x0A5FC2), RGB(0x2975D6))
        case .purple: (RGB(0x6A3FB5), RGB(0x895FD5))
        case .pink: (RGB(0xB02A68), RGB(0xC94482))
        case .orange: (RGB(0xA84A00), RGB(0xBE5A0A))
        case .graphite: (RGB(0x4A5450), RGB(0x6B7772))
        case .teal: (RGB(0x00707A), RGB(0x0A7F8A))
        case .indigo: (RGB(0x3F45C8), RGB(0x5E63DA))
        case .red: (RGB(0xC0262D), RGB(0xD2373E))
        case .amber: (RGB(0x8A5A00), RGB(0x9C6600))
        case .custom: { let c = Self.customColor.readableWithWhite; return (c, c) }()
        }
    }

    /// Nil is the app's own green.
    var tint: Color? {
        switch self {
        case .green: nil
        default: RGB.pair(rgb.light, rgb.dark)
        }
    }

    var swatch: Color { tint ?? Color("AccentColor") }
}

// MARK: - Style

/// A whole look: backgrounds, card surfaces, status lights and session controls, chosen together.
enum AppStyle: String, CaseIterable, Identifiable {
    /// The system's own grouped look. What everyone had before styles.
    case standard
    /// Pure white or black, outlined cards, deeper status colors.
    case contrast
    /// True black for OLED screens. Always dark.
    case midnight
    /// Warm paper and ink.
    case paper
    /// Deep blue evening. Always dark.
    case dusk

    var id: String { rawValue }
    static let key = "appearance.style"

    var name: String {
        switch self {
        case .standard: String(localized: "Standard")
        case .contrast: String(localized: "High Contrast")
        case .midnight: String(localized: "Midnight")
        case .paper: String(localized: "Paper")
        case .dusk: String(localized: "Dusk")
        }
    }

    var blurb: String {
        switch self {
        case .standard: String(localized: "The system's own look.")
        case .contrast: String(localized: "Outlined cards and stronger colors, easier to read in sunlight.")
        case .midnight: String(localized: "True black, easy on OLED screens and batteries. Always dark.")
        case .paper: String(localized: "Warm paper and ink, in light and dark.")
        case .dusk: String(localized: "Deep blue, calm at night. Always dark.")
        }
    }

    /// Styles that are made for one look.
    var forcedScheme: ColorScheme? {
        switch self {
        case .midnight, .dusk: .dark
        default: nil
        }
    }

    // Light and dark hex values. Standard uses system colors instead (it follows Increase Contrast).
    struct Palette {
        var background, surface: RGB
        var border: RGB?
        var ready, noAccess, off: RGB
    }

    /// Nil for Standard, which uses the system's colors.
    var palettes: (light: Palette, dark: Palette)? {
        switch self {
        case .standard: return nil
        case .contrast:
            return (Palette(background: RGB(0xFFFFFF), surface: RGB(0xFFFFFF), border: RGB(0x3A3A3C),
                            ready: RGB(0x005C26), noAccess: RGB(0xC0001A), off: RGB(0x5C5C63)),
                    Palette(background: RGB(0x000000), surface: RGB(0x000000), border: RGB(0xD1D1D6),
                            ready: RGB(0x45E06F), noAccess: RGB(0xFF6B6B), off: RGB(0xAEAEB2)))
        case .midnight:
            let p = Palette(background: RGB(0x000000), surface: RGB(0x0F0F11), border: RGB(0x26262A),
                            ready: RGB(0x30D158), noAccess: RGB(0xFF453A), off: RGB(0x8E8E93))
            return (p, p)
        case .paper:
            return (Palette(background: RGB(0xF3EEE4), surface: RGB(0xFFFCF5), border: RGB(0xE2D8C6),
                            ready: RGB(0x2E7A3A), noAccess: RGB(0xB3261E), off: RGB(0x857B6C)),
                    Palette(background: RGB(0x1B1916), surface: RGB(0x28241F), border: RGB(0x3B352D),
                            ready: RGB(0x6CC47A), noAccess: RGB(0xF2766B), off: RGB(0x9C9284)))
        case .dusk:
            let p = Palette(background: RGB(0x0E1326), surface: RGB(0x18203A), border: RGB(0x2A3558),
                            ready: RGB(0x5EE38A), noAccess: RGB(0xFF7A85), off: RGB(0x8A93B2))
            return (p, p)
        }
    }

    private func pick(_ f: (Palette) -> RGB, system: Color) -> Color {
        guard let p = palettes else { return system }
        return RGB.pair(f(p.light), f(p.dark))
    }

    #if os(iOS)
    var background: Color { pick(\.background, system: Color(.systemGroupedBackground)) }
    var surface: Color { pick(\.surface, system: Color(.secondarySystemGroupedBackground)) }
    #else
    var background: Color { pick(\.background, system: .clear) }
    var surface: Color { pick(\.surface, system: .clear) }
    #endif

    /// An outline around cards, or nil.
    var border: Color? {
        guard let p = palettes, let l = p.light.border, let d = p.dark.border else { return nil }
        return RGB.pair(l, d)
    }
    var borderWidth: CGFloat { self == .contrast ? 1.5 : 1 }
    /// Cards float on a soft shadow only in the light, paper-like styles.
    var shadow: Bool { self == .standard || self == .paper }

    var ready: Color { pick(\.ready, system: .green) }
    var noAccess: Color { pick(\.noAccess, system: .red) }
    var off: Color { pick(\.off, system: .gray) }

    /// The fill behind session controls, over the Mac's picture (always dark).
    var chrome: Color {
        switch self {
        case .standard: .white.opacity(0.12)
        case .contrast: .white.opacity(0.2)
        case .midnight: .white.opacity(0.1)
        case .paper: RGB(0xF3E6CF).color.opacity(0.16)
        case .dusk: RGB(0x8A9BFF).color.opacity(0.2)
        }
    }
    /// An outline on session controls, or nil.
    var chromeStroke: Color? { self == .contrast ? .white.opacity(0.6) : nil }
}

extension EnvironmentValues {
    @Entry var appStyle: AppStyle = .standard
}

// MARK: - Light or dark

enum Look: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var name: String {
        switch self {
        case .system: String(localized: "Automatic")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }
    var scheme: ColorScheme? { self == .system ? nil : (self == .light ? .light : .dark) }
    static let key = "appearance.look"
}

// MARK: - Applying it

private struct Themed: ViewModifier {
    var scheme = true
    @AppStorage(Theme.key) private var theme = Theme.green
    @AppStorage(Theme.customKey) private var custom = ""      // redraws when the custom color changes
    @AppStorage(Look.key) private var look = Look.system
    @AppStorage(AppStyle.key) private var style = AppStyle.standard

    func body(content: Content) -> some View {
        content
            .tint(theme.tint)
            .environment(\.appStyle, style)
            .preferredColorScheme(scheme ? (style.forcedScheme ?? look.scheme) : nil)
    }
}

extension View {
    /// Accent, style and light or dark.
    func themed() -> some View { modifier(Themed()) }
    /// Accent and style only, for screens that choose their own light or dark (sessions).
    func themedTint() -> some View { modifier(Themed(scheme: false)) }
}

/// The Mac app's appearance settings. The iPhone and iPad app has its own page (AppearancePage).
struct AppearanceSettings: View {
    @AppStorage(Theme.key) private var theme = Theme.green
    @AppStorage(Look.key) private var look = Look.system

    var body: some View {
        LabeledContent("Color") {
            HStack(spacing: 10) {
                ForEach(Theme.classic) { t in
                    Button { theme = t } label: {
                        Circle().fill(t.swatch).frame(width: 24, height: 24)
                            .overlay { if t == theme { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t.name)
                    .accessibilityLabel(t.name)
                    .accessibilityAddTraits(t == theme ? .isSelected : [])
                }
            }
        }
        Picker("Look", selection: $look) {
            ForEach(Look.allCases) { Text($0.name).tag($0) }
        }
    }
}

// MARK: - Session controls

private struct ChromeFill<S: InsettableShape>: ViewModifier {
    let on: Bool
    let shape: S
    @Environment(\.appStyle) private var style
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(style.chrome), in: shape)
            .overlay {
                // Increase Contrast: every control gets a clear edge, not only the styles that draw one.
                if !on, contrast == .increased {
                    shape.strokeBorder(Color.white.opacity(0.7), lineWidth: 1.5)
                } else if !on, let s = style.chromeStroke {
                    shape.strokeBorder(s, lineWidth: 1)
                }
            }
    }
}

extension View {
    /// The fill of a control over the Mac's picture: the accent when on, the style's own otherwise.
    func chromeFill<S: InsettableShape>(_ on: Bool = false, in shape: S) -> some View { modifier(ChromeFill(on: on, shape: shape)) }
}
