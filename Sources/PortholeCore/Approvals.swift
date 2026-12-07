// SPDX-License-Identifier: Apache-2.0
// Questions a Mac asks its person, answered on the Mac or on a device the person chose (an `approve` session,
// docs/PROTOCOL.md). They travel only over Open0's own authenticated connection, never in a push.

import Foundation

/// Something the Mac is waiting on.
public struct ApprovalRequest: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// A device on the tailnet wants to use the Mac for the first time. `from` is its name.
        case device
        /// An AI app on the Mac asks for a scope. `from` is the app, `scope` "see", "control" or "clipboard".
        case aiAccess
        /// An AI app asks the person a yes/no question (`ask_person`). `from` is the app, `question` its words.
        case question
    }
    public var id: String
    public var kind: Kind
    /// Who asks: a device or app name, for display only.
    public var from: String
    public var scope: String?
    public var question: String?
    /// Seconds until the Mac stops waiting and takes it as no. Relative, so clocks needn't agree.
    public var secondsLeft: Int

    public init(id: String, kind: Kind, from: String, scope: String? = nil, question: String? = nil, secondsLeft: Int) {
        self.id = id
        self.kind = kind
        self.from = from
        self.scope = scope
        self.question = question
        self.secondsLeft = secondsLeft
    }

    /// Limits for what a request may carry, checked by both sides.
    public static let maxFrom = 80
    public static let maxQuestion = 300

    /// The same request with its text cut to the limits and the time kept sane.
    public var checked: ApprovalRequest {
        var r = self
        r.from = String(from.prefix(Self.maxFrom))
        r.question = question.map { String($0.prefix(Self.maxQuestion)) }
        r.scope = scope.map { String($0.prefix(16)) }
        r.secondsLeft = min(max(secondsLeft, 0), 600)
        return r
    }
}

/// The device's answer. Allow from a device is always "this time", never "always".
public struct ApprovalAnswer: Codable, Sendable, Equatable {
    public var id: String
    public var allow: Bool
    public init(id: String, allow: Bool) {
        self.id = id
        self.allow = allow
    }
}

/// The Mac stopped waiting: someone answered (here, on the Mac or on another device) or time ran out.
public struct ApprovalClosed: Codable, Sendable, Equatable {
    public var id: String
    /// Sent only to the device whose answer was taken.
    public var yours: Bool?
    public init(id: String, yours: Bool? = nil) {
        self.id = id
        self.yours = yours
    }
}
