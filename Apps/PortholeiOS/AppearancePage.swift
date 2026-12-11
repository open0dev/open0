// SPDX-License-Identifier: Apache-2.0
// Settings › Appearance: a live preview, then style, accent color, light or dark, and how Macs are shown.

import SwiftUI

struct AppearancePage: View {
    @AppStorage(AppStyle.key) private var style = AppStyle.standard
    @AppStorage(Theme.key) private var theme = Theme.green
    @AppStorage(Theme.customKey) private var customHex = ""
    @AppStorage(Look.key) private var look = Look.system
    @AppStorage(MacLayout.key) private var layout = MacLayout.saved

    var body: some View {
        Form {
            Section {
                ThemePreview(style: style, layout: layout)
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            }
            Section {
                StylePicker(style: $style)
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            } header: {
                Text("Style")
            } footer: {
                Text(style.blurb)
            }
            Section {
                AccentPicker(theme: $theme, customHex: $customHex)
                ColorPicker("Custom Color", selection: customColor, supportsOpacity: false)
            } header: {
                Text("Accent Color")
            } footer: {
                if theme == .custom, Theme.customColor != Theme.customColor.readableWithWhite {
                    Text("Made a little darker so white text on it stays readable.")
                }
            }
            Section {
                Picker("Look", selection: $look) {
                    ForEach(Look.allCases) { Text($0.name).tag($0) }
                }
                .disabled(style.forcedScheme != nil)
                Picker("Show computers as", selection: $layout) {
                    ForEach(MacLayout.allCases) { Label($0.name, systemImage: $0.symbol).tag($0) }
                }
            } footer: {
                if style.forcedScheme != nil { Text("\(style.name) is always dark.") }
            }
            if AppIcon.supported {
                Section("App Icon") { AppIconPicker() }
            }
        }
        .themedForm()
        .onChange(of: theme) { WatchBridge.shared.settingChanged() }
        .onChange(of: customHex) { WatchBridge.shared.settingChanged() }
        .onChange(of: layout) { _, now in UserDefaults.standard.set(now != .cards, forKey: HomeView.listKey) }       // for an older version, if reinstalled
    }

    /// Picking a custom color also selects it.
    private var customColor: Binding<Color> {
        Binding(get: { Theme.customColor.color }, set: { c in
            guard let rgb = RGB(c) else { return }
            customHex = rgb.string
            theme = .custom
        })
    }
}

// MARK: - Preview

/// The Macs screen in miniature, in light and dark (or dark only, for styles that are always dark).
private struct ThemePreview: View {
    let style: AppStyle
    let layout: MacLayout

    var body: some View {
        HStack(spacing: 10) {
            if style.forcedScheme == nil {
                pane.environment(\.colorScheme, .light)
            }
            pane.environment(\.colorScheme, .dark)
        }
        .environment(\.appStyle, style)
        .dynamicTypeSize(.small ... .large)       // a picture of the screen, not text to read
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Preview"))
        .accessibilityValue(Text(verbatim: style.name))
    }

    private var pane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Computers").font(.subheadline.bold()).padding(.leading, 2)
            if layout == .cards {
                HStack(spacing: 6) {
                    MiniMac(name: "Studio", status: .ready, card: true)
                    MiniMac(name: "Office", status: .off(""), card: true)
                }
            } else {
                MiniMac(name: "Studio", status: .ready, card: false)
                MiniMac(name: "Office", status: .off(""), card: false)
                MiniMac(name: "Lab", status: .noAccess(""), card: false)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(PreviewBackground())
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator))
    }
}

private struct PreviewBackground: View {
    @Environment(\.appStyle) private var style
    var body: some View { style.background }
}

private struct MiniMac: View {
    let name: String
    let status: MacStatus
    let card: Bool
    @Environment(\.appStyle) private var style

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Group {
            if card {
                VStack(alignment: .leading, spacing: 4) {
                    icon
                    Text(verbatim: name).font(.caption2.weight(.semibold)).lineLimit(1)
                    StatusLight(status: status)
                    Capsule().fill(.tint).frame(height: 12)
                }
            } else {
                HStack(spacing: 5) {
                    icon
                    Text(verbatim: name).font(.caption2.weight(.semibold)).lineLimit(1)
                    StatusLight(status: status)
                    Spacer(minLength: 0)
                    Capsule().fill(.tint).frame(width: 20, height: 10)
                }
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.surface, in: shape)
        .overlay { if let b = style.border { shape.strokeBorder(b, lineWidth: 1) } }
        .shadow(color: .black.opacity(style.shadow ? 0.08 : 0), radius: 3, y: 1)
    }

    private var icon: some View {
        Image(systemName: "desktopcomputer").font(.system(size: 9))
            .foregroundStyle(.tint)
            .frame(width: 16, height: 16)
            .background(.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

// MARK: - Style

private struct StylePicker: View {
    @Binding var style: AppStyle
    /// Wider cells as the text grows, so a name isn't split across lines.
    @ScaledMetric(relativeTo: .caption) private var cell: CGFloat = 92

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(cell, 150)), spacing: 10, alignment: .top)], spacing: 12) {
            ForEach(AppStyle.allCases) { s in
                Button { style = s } label: {
                    VStack(spacing: 6) {
                        StyleTile(style: s, selected: s == style)
                        Text(s.name).font(.caption.weight(s == style ? .semibold : .regular))
                            .foregroundStyle(s == style ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(s.name)
                .accessibilityHint(s.blurb)
                .accessibilityAddTraits(s == style ? .isSelected : [])
            }
        }
    }
}

/// A swatch of a style: its background, a card with a status light, and the accent.
private struct StyleTile: View {
    let style: AppStyle
    let selected: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack {
            style.background
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Circle().fill(.tint).frame(width: 10, height: 10)
                    Capsule().fill(.primary.opacity(0.5)).frame(width: 26, height: 4)
                }
                HStack(spacing: 4) {
                    StatusLight(status: .ready)
                    StatusLight(status: .noAccess(""))
                    StatusLight(status: .off(""))
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay { if let b = style.border { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(b, lineWidth: 1) } }
            .padding(8)
        }
        .environment(\.appStyle, style)
        .environment(\.colorScheme, style.forcedScheme ?? scheme)
        .frame(height: 64)
        .clipShape(shape)
        .overlay(shape.strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: selected ? 3 : 1))
        .accessibilityHidden(true)
    }
}

// MARK: - Accent

private struct AccentPicker: View {
    @Binding var theme: Theme
    @Binding var customHex: String

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 6)], spacing: 6) {
            ForEach(Theme.allCases) { t in
                Button { theme = t } label: {
                    Circle().fill(t.swatch).frame(width: 30, height: 30)
                        .overlay {
                            if t == .custom {
                                Circle().strokeBorder(AngularGradient(colors: [.red, .yellow, .green, .blue, .purple, .red], center: .center), lineWidth: 3)
                            }
                        }
                        .overlay { if t == theme { Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.white) } }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.name)
                .accessibilityAddTraits(t == theme ? .isSelected : [])
            }
        }
        .padding(.vertical, 2)
        .id(customHex)      // redraws the custom swatch
    }
}

// MARK: - App icon

/// Alternate Home Screen icons: the same glass in other colors (scripts/app-icons.swift).
enum AppIcon: String, CaseIterable, Identifiable {
    case green, blue, purple, pink, orange, graphite, midnight
    var id: String { rawValue }

    static var supported: Bool { UIApplication.shared.supportsAlternateIcons }
    static var current: AppIcon {
        guard let n = UIApplication.shared.alternateIconName else { return .green }
        return allCases.first { $0.iconName == n } ?? .green
    }

    /// The icon set's name; nil is the main icon.
    var iconName: String? { self == .green ? nil : "AppIcon-" + rawValue.capitalized }
    var preview: String { "IconPreview-" + rawValue.capitalized }

    var name: String {
        switch self {
        case .green: String(localized: "Green")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        case .orange: String(localized: "Orange")
        case .graphite: String(localized: "Graphite")
        case .midnight: String(localized: "Midnight")
        }
    }
}

private struct AppIconPicker: View {
    @State private var icon = AppIcon.current
    @State private var failed = false
    @ScaledMetric(relativeTo: .caption) private var cell: CGFloat = 72

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(cell, 150)), spacing: 8, alignment: .top)], spacing: 12) {
            ForEach(AppIcon.allCases) { i in
                Button { choose(i) } label: {
                    VStack(spacing: 5) {
                        Image(i.preview).resizable().frame(width: 58, height: 58)
                            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(i == icon ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: i == icon ? 3 : 0.5))
                        Text(i.name).font(.caption).foregroundStyle(i == icon ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(i.name)
                .accessibilityAddTraits(i == icon ? .isSelected : [])
            }
        }
        .padding(.vertical, 6)
        .alert("Couldn't change the icon", isPresented: $failed) { Button("OK") {} }
    }

    private func choose(_ i: AppIcon) {
        guard i != icon else { return }
        let before = icon
        icon = i
        UIApplication.shared.setAlternateIconName(i.iconName) { error in
            if error != nil { Task { @MainActor in icon = before; failed = true } }
        }
    }
}

extension View {
    /// The style's background behind a settings list.
    func themedForm() -> some View { modifier(ThemedForm()) }
}

private struct ThemedForm: ViewModifier {
    @Environment(\.appStyle) private var style
    func body(content: Content) -> some View {
        if style == .standard {
            content
        } else {
            content.scrollContentBackground(.hidden).background(style.background)
        }
    }
}
