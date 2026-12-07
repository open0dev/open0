// SPDX-License-Identifier: Apache-2.0
// What an AI app on this Mac may do: the settings, the grants a person gave, and the limits that aren't settings.
// See docs/AI-CONNECTOR.md §3.

import Foundation

/// Settings › AI. Everything starts off.
public struct AISettings: Codable, Equatable, Sendable {
    /// The main switch. While it's off there is no socket at all.
    public var enabled = false
    /// Click, type, scroll and keys. Seeing the screen comes with `enabled`.
    public var allowControl = false
    public var allowClipboard = false
    /// Bundle IDs left out of screenshots and never clicked or typed into.
    public var blockedApps = AISettings.defaultBlockedApps
    /// Ask the person before an AI presses or clicks a button such as Send, Buy or Delete. On by default
    /// (docs/AI-NEXT.md): Open0's own check, whatever the AI asked.
    public var confirmButtons = true
    /// The words that make a button sensitive. Matched as whole words, ignoring case.
    public var sensitiveWords = AISettings.defaultSensitiveWords

    public static let defaultBlockedApps = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.keychainaccess",
        "com.apple.Passwords", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal", "in.sinew.Enpass-Desktop",
        "com.keepassium.KeePassium", "org.keepassxc.keepassxc",
    ]

    public static let defaultSensitiveWords = [
        "Send", "Buy", "Pay", "Purchase", "Order", "Checkout", "Check Out", "Delete", "Erase", "Remove", "Trash",
        "Submit", "Publish", "Post", "Transfer", "Confirm", "Subscribe", "Sign",
    ]

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AISettings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        allowControl = try c.decodeIfPresent(Bool.self, forKey: .allowControl) ?? d.allowControl
        allowClipboard = try c.decodeIfPresent(Bool.self, forKey: .allowClipboard) ?? d.allowClipboard
        blockedApps = try c.decodeIfPresent([String].self, forKey: .blockedApps) ?? d.blockedApps
        confirmButtons = try c.decodeIfPresent(Bool.self, forKey: .confirmButtons) ?? d.confirmButtons
        sensitiveWords = try c.decodeIfPresent([String].self, forKey: .sensitiveWords) ?? d.sensitiveWords
    }
}

public enum AIScope: String, Codable, Sendable, CaseIterable {
    case see, control, clipboard
}

/// An app the person chose "Always Allow" for. Keyed by code-signing identity, not by the name it gives.
public struct AIApp: Codable, Identifiable, Equatable, Sendable {
    /// "team:TEAMID:identifier" for an app signed with a Developer ID, otherwise "path:/full/path".
    public var id: String
    public var name: String
    public var scopes: Set<AIScope>
    public var allowedAt: Date
    public var lastUsed: Date?
}

/// The person's answer to "Claude wants to …".
public enum AIConsent: Sendable, Equatable {
    case deny, once, always
}

/// Per-connection decisions. Not thread-safe: the caller serializes (tool calls run one at a time).
struct AIPolicy {
    enum Decision: Equatable {
        case allowed
        case askPerson
        case refused(String)
    }

    static let controlLapse: TimeInterval = 30 * 60
    static let maxTypeLength = 1000
    static let inputPerSecond = 10
    static let screenshotsPerSecond = 2

    /// Given for this connection only.
    private(set) var granted: Set<AIScope> = []
    private var lastControl: Date?
    private var inputTimes: [Date] = []
    private var screenshotTimes: [Date] = []

    func check(_ scope: AIScope, settings: AISettings, app: AIApp?, now: Date = Date()) -> Decision {
        guard settings.enabled else { return .refused("AI access is off. Turn it on in Open0 › Settings › AI on the Mac.") }
        switch scope {
        case .see: break
        case .control:
            guard settings.allowControl else {
                return .refused("Control is off. The person at the Mac can turn on “Let AI apps control this Mac” in Open0 › Settings › AI.")
            }
        case .clipboard:
            guard settings.allowClipboard else {
                return .refused("The clipboard is off. The person at the Mac can turn it on in Open0 › Settings › AI.")
            }
        }
        // A control grant, "Always" included, lapses after half an hour without an action: then the person is asked again.
        if scope == .control, let lastControl, now.timeIntervalSince(lastControl) > Self.controlLapse { return .askPerson }
        if granted.contains(scope) || app?.scopes.contains(scope) == true { return .allowed }
        return .askPerson
    }

    mutating func grant(_ scope: AIScope) {
        granted.insert(scope)
        if scope == .control { lastControl = nil }
    }

    /// Call after each control action, so a quiet grant lapses.
    mutating func usedControl(now: Date = Date()) {
        lastControl = now
    }

    /// False when over the limit; counts the call otherwise.
    mutating func admitInput(now: Date = Date()) -> Bool { Self.admit(&inputTimes, Self.inputPerSecond, now) }
    mutating func admitScreenshot(now: Date = Date()) -> Bool { Self.admit(&screenshotTimes, Self.screenshotsPerSecond, now) }

    private static func admit(_ times: inout [Date], _ limit: Int, _ now: Date) -> Bool {
        times.removeAll { now.timeIntervalSince($0) >= 1 }
        guard times.count < limit else { return false }
        times.append(now)
        return true
    }
}
