// SPDX-License-Identifier: Apache-2.0
// Keeps Siri, Spotlight, widgets and the Live Activity in step with the app.

import ActivityKit
import AppIntents
import CoreSpotlight
import PortholeCore
import SwiftUI
import WidgetKit

struct PortholeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenMacIntent(),
                    phrases: [     // Apple refuses "Mac" in a phrase
                        "Open \(\.$target) in \(.applicationName)", "Show \(\.$target) in \(.applicationName)", "Connect with \(.applicationName)"],
                    shortTitle: "Open Computer", systemImageName: "desktopcomputer")
        AppShortcut(intent: OpenTerminalIntent(),
                    phrases: ["Open a terminal on \(\.$target) in \(.applicationName)", "Open a terminal in \(.applicationName)"],
                    shortTitle: "Open Terminal", systemImageName: "terminal")
    }
}

@MainActor
enum SystemLinks {
    static let key = "systemLinks"
    private static let domain = "macs"
    static var on: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    static func update(_ hosts: [PairedHost]) {
        WatchBridge.shared.update(hosts)
        // Widgets, controls, Siri and Spotlight share this list, and need Premium.
        let macs = on && Premium.shared.keepsExtras ? hosts.filter { !$0.needsPairing }.map { ListedMac(id: $0.id, name: $0.name, terminal: $0.noTerminal != true, last: $0.lastConnected, symbol: $0.device?.symbol) } : []
        let names = MacList.read().map { [$0.id, $0.name] }
        guard MacList.write(macs) else { return }
        WidgetCenter.shared.reloadAllTimelines()
        if #available(iOS 18, *) { ControlCenter.shared.reloadAllControls() }
        guard names != macs.map({ [$0.id, $0.name] }) else { return }     // only the time of use changed
        PortholeShortcuts.updateAppShortcutParameters()
        let items = macs.map { m in
            let a = CSSearchableItemAttributeSet(contentType: .item)
            a.displayName = m.name
            a.title = m.name
            a.contentDescription = String(localized: "Open this computer in Open0")
            return CSSearchableItem(uniqueIdentifier: m.id, domainIdentifier: domain, attributeSet: a)
        }
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            if !items.isEmpty { index.indexSearchableItems(items) }
        }
    }
}

/// One Live Activity per open session.
@MainActor
final class SessionActivity {
    static let key = "liveActivity"
    static var on: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    private var activity: Activity<SessionAttributes>?
    private var since = Date()
    private var keepsRunning = false

    /// Left by an earlier run that ended without saying so.
    static func endLeftovers() {
        for a in Activity<SessionAttributes>.activities { Task { await a.end(nil, dismissalPolicy: .immediate) } }
    }

    func connected(_ host: PairedHost, kind: SessionKind, keepsRunning: Bool) {
        guard Self.on, host.id != DemoMac.id, Premium.shared.unlocked, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        self.keepsRunning = keepsRunning
        if activity != nil { return show(.connected) }
        since = Date()
        let a = SessionAttributes(mac: AppLock.shared.policy.on ? nil : host.name, terminal: kind == .terminal,
                                  link: OpenLink(mac: host.id, terminal: kind == .terminal).url)
        activity = try? Activity.request(attributes: a, content: content(.connected))
    }

    func left() { show(keepsRunning ? .running : .away) }
    func returned() { show(.connected) }

    func end() {
        guard let a = activity else { return }
        activity = nil
        Task { await a.end(nil, dismissalPolicy: .immediate) }
    }

    private func show(_ phase: SessionAttributes.ContentState.Phase) {
        guard let a = activity else { return }
        let c = content(phase)
        Task { await a.update(c) }
    }

    private func content(_ phase: SessionAttributes.ContentState.Phase) -> ActivityContent<SessionAttributes.ContentState> {
        ActivityContent(state: .init(phase: phase, since: since), staleDate: nil)
    }
}

extension View {
    /// Follows a session with a Live Activity.
    func liveActivity(_ model: SessionModel) -> some View { modifier(FollowSession(model: model)) }
}

private struct FollowSession: ViewModifier {
    @ObservedObject var model: SessionModel
    @State private var activity = SessionActivity()
    @State private var watchID = UUID().uuidString
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onChange(of: model.state) { _, state in
                switch state {
                case .connected:
                    activity.connected(model.host, kind: model.kind, keepsRunning: model.kind == .terminal && model.shellStays)
                    WatchBridge.shared.began(watchID, mac: model.host.id, kind: model.kind) { [weak model] in model?.stop() }
                // Ended while away is what iOS does to a paused app: keep the way back.
                case .ended:
                    WatchBridge.shared.ended(watchID)
                    if phase == .active { activity.end() }
                case .connecting: break
                }
            }
            .onChange(of: phase) { _, now in
                if now == .background { activity.left() }
                if now == .active { if model.state == .connected { activity.returned() } else { activity.end() } }
            }
            .onDisappear { activity.end(); WatchBridge.shared.ended(watchID) }
    }
}
