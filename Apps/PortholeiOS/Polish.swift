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

/// The animation, or none when Reduce Motion is on: things change in place instead of sliding or growing.
@MainActor
func calm(_ animation: Animation? = .default) -> Animation? {
    UIAccessibility.isReduceMotionEnabled ? nil : animation
}

/// Announced by VoiceOver.
@MainActor
func announce(_ text: String) {
    guard UIAccessibility.isVoiceOverRunning else { return }
    AccessibilityNotification.Announcement(text).post()
}

extension View {
    /// VoiceOver says when a session connects, reconnects, waits for the Mac to allow it, or ends (and why).
    func spokenStatus(_ model: SessionModel) -> some View { modifier(SpokenStatus(model: model)) }
}

private struct SpokenStatus: ViewModifier {
    @ObservedObject var model: SessionModel

    func body(content: Content) -> some View {
        content
            .onChange(of: model.state) { old, state in
                switch state {
                case .connected: announce(String(localized: "Connected to \(model.host.name)"))
                case .ended(let reason): announce(String(localized: "Disconnected. \(reason)"))
                case .connecting:
                    if case .ended = old { announce(String(localized: "Reconnecting to \(model.host.name)")) }
                }
            }
            .onChange(of: model.waitingForApproval) { _, waiting in
                if waiting { announce(String(localized: "Waiting for \(model.host.name) to allow this device…")) }
            }
            .onChange(of: model.terminalQuiet) { _, quiet in
                if quiet { announce(String(localized: "The Mac may be asking for permission. Answer on the Mac.")) }
            }
    }
}

// MARK: - Tips

struct ExtrasTip: Tip {
    static let connected = Event(id: "connected")
    var title: Text { Text("More than the picture") }
    var message: Text? { Text("Touch ••• for the computer's clipboard, files, sound and displays. You can also drop files on the picture.") }
    var image: Image? { Image(systemName: "ellipsis.circle") }
    var rules: [Rule] { #Rule(Self.connected) { $0.donations.count >= 2 } }
    var options: [TipOption] { MaxDisplayCount(3) }
}

struct FasterTip: Tip {
    var title: Text { Text("Open a computer faster") }
    var message: Text? { Text("Add the Your Computers widget or the Control Center button, or ask Siri to open a computer in Open0.") }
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
