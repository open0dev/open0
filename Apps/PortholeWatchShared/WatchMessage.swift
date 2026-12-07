// SPDX-License-Identifier: Apache-2.0
// What the iPhone app and the Watch app say to each other over WatchConnectivity (docs/WATCH.md).
// Names, kinds, times and pending requests only: never an address, key, secret, pairing link or password.
// The Watch opens no sessions itself; the iPhone does the work and answers.

import Foundation

/// Everything the Watch shows, as the iPhone last knew it.
struct WatchState: Codable, Equatable, Sendable {
    var macs: [WatchMac] = []
    var requests: [WatchRequest] = []
    /// When the iPhone made this.
    var asOf: Date = .distantPast
    /// The iPhone's "Answer from Apple Watch" setting. Off: the Watch only shows.
    var answers = true
    /// The iPhone app's accent color as "RRGGBB" (its dark mode shade), so the Watch matches. Nil: the Watch's own.
    var accent: String?

    var sessionCount: Int { macs.reduce(0) { $0 + $1.sessions.count } }
    var macsWithSessions: Int { macs.filter { !$0.sessions.isEmpty }.count }
    func pending(now: Date = Date()) -> [WatchRequest] { requests.filter { $0.expires > now }.sorted { $0.expires < $1.expires } }
}

struct WatchMac: Codable, Equatable, Identifiable, Sendable {
    var mac: ListedMac
    /// Nil = not known. True when the iPhone reached it recently.
    var online: Bool?
    var sessions: [WatchSession] = []
    var id: String { mac.id }
}

/// One connected screen, terminal or AI app. `here` is the iPhone's own session.
struct WatchSession: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case screen, terminal, ai }
    var id: String
    var peer: String
    var kind: Kind
    var since: Date
    var here = false
}

/// A question the Mac asks while it waits; deleted when answered or expired.
struct WatchRequest: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// An AI app asks to See, Control or use the Clipboard.
        case consent
        /// An AI app wants to press a sensitive button, or asks the person (`ask_person`).
        case confirm
        /// A new device asks to pair over Tailcat; `code` must match the device's.
        case pairing
        /// "Ask before each connection" (M2).
        case connect
    }
    var id: String
    var kind: Kind
    var macID: String
    var macName: String
    /// The app or device asking.
    var from: String
    /// What it wants, in plain words, made on the iPhone.
    var text: String
    var code: String?
    var expires: Date
}

/// What the Watch asks the iPhone to do.
enum WatchCommand: Codable, Equatable, Sendable {
    case refresh
    case answer(request: String, allow: Bool)
    case disconnect(mac: String, session: String)
    case stopAI(mac: String)
    case endAll(pauseMinutes: Int?)
}

/// The iPhone's reply: what really happened, never more, and the new state.
struct WatchReply: Codable, Equatable, Sendable {
    var ok: Bool
    var message: String?
    var state: WatchState?
}

enum WatchWire {
    static let stateKey = "state", commandKey = "command", replyKey = "reply"

    static func encode<T: Encodable>(_ v: T) -> Data? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return try? e.encode(v)
    }

    static func decode<T: Decodable>(_ t: T.Type, _ any: Any?) -> T? {
        guard let d = any as? Data else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return try? dec.decode(t, from: d)
    }
}
