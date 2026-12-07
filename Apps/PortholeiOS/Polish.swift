// SPDX-License-Identifier: Apache-2.0
// Glass, tips and motion that follow the system's settings.

import SwiftUI
import TipKit

extension View {
    /// Liquid Glass where the system has it. Both follow Reduce Transparency.
    @ViewBuilder
    func panelGlass<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }

    /// Glass over the Mac's picture. Its controls are white, so the glass keeps a dark tint whatever the Mac shows:
    /// plain glass turns light over a light window, and the controls vanish into it.
    @ViewBuilder
    func sessionGlass<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            glassEffect((interactive ? Glass.regular.interactive() : .regular).tint(.black.opacity(0.5)), in: shape)
        } else {
            background(.ultraThinMaterial, in: shape).background(Color.black.opacity(0.4), in: shape)
        }
    }

    /// Fades only, when motion is reduced.
    func calmAnimation<V: Equatable>(_ value: V) -> some View { modifier(CalmAnimation(value: value)) }
}

private struct CalmAnimation<V: Equatable>: ViewModifier {
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduce
    func body(content: Content) -> some View { content.animation(reduce ? .easeInOut(duration: 0.15) : .snappy, value: value) }
}

/// Announced by VoiceOver.
@MainActor
func announce(_ text: String) {
    guard UIAccessibility.isVoiceOverRunning else { return }
    AccessibilityNotification.Announcement(text).post()
}

// MARK: - Tips

struct ExtrasTip: Tip {
    static let connected = Event(id: "connected")
    var title: Text { Text("More than the picture") }
    var message: Text? { Text("Touch ••• for the Mac's clipboard, files, sound and displays. You can also drop files on the picture.") }
    var image: Image? { Image(systemName: "ellipsis.circle") }
    var rules: [Rule] { #Rule(Self.connected) { $0.donations.count >= 2 } }
    var options: [TipOption] { MaxDisplayCount(3) }
}

struct FasterTip: Tip {
    var title: Text { Text("Open a Mac faster") }
    var message: Text? { Text("Add the Your Macs widget or the Control Center button, or ask Siri to open a Mac in Open0.") }
    var image: Image? { Image(systemName: "bolt") }
    var rules: [Rule] { #Rule(ExtrasTip.connected) { $0.donations.count >= 3 } }
    var options: [TipOption] { MaxDisplayCount(3) }
}

enum AppTips {
    static func start() {
        // Never in tests or screenshots.
        guard NSClassFromString("XCTestCase") == nil, UserDefaults.standard.string(forKey: "demo") == nil else { return }
        try? Tips.configure([.displayFrequency(.daily)])
    }
}
