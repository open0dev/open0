// SPDX-License-Identifier: Apache-2.0
// A durable record of who connected, paired or was turned away, kept on this Mac only.
// A 0600 append-only text file next to host.json, capped in size. Never leaves the Mac.

import Foundation
import PortholeCore

public final class AuditLog: @unchecked Sendable {
    public let url: URL
    private let queue = DispatchQueue(label: "app.porthole.audit")
    private let stamp = ISO8601DateFormatter()
    /// Trimmed back to about half this when it grows past it, so the file can't grow without bound.
    private static let maxBytes = 256 * 1024

    public init(directory: URL) {
        url = directory.appendingPathComponent("audit.log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
    }

    /// Records an event, if it's one worth keeping. Runs off the caller's thread.
    public func record(_ event: HostEvent) {
        guard let line = Self.line(for: event) else { return }
        let entry = "[\(stamp.string(from: Date()))] \(line)\n"
        queue.async { [url] in
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(entry.utf8))
            }
            Self.trim(url)
        }
    }

    /// The most recent lines, newest last. For showing in the app.
    public func recent(_ limit: Int = 500) -> [String] {
        queue.sync {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").suffix(limit).map(String.init)
        }
    }

    static func line(for event: HostEvent) -> String? {
        switch event {
        case .stateChanged, .pairingOpened, .pairingClosed: return nil   // too noisy to keep
        case .pairingRequested(let r): return "Pairing requested by \(r.name)"   // never the code
        case .paired(let name): return "Paired with \(name)"
        case .allowed(let name): return "Allowed \(name) over Tailscale"
        case .revoked(let name, let reason): return "Removed \(name) (\(reason))"
        case .sessionStarted(let s): return "\(s.peerName) connected (\(String(describing: s.kind)))"
        case .sessionEnded(let s): return "\(s.peerName) disconnected"
        case .refused(let why): return "Refused a connection (\(why))"
        case .error(let message): return "Error: \(message)"
        case .aiRequested(let r): return "AI: \(r.peer.detail) asked to \(r.scope.phrase)"
        case .aiStarted(let s): return "AI: \(s.peer.detail) connected"
        case .aiEnded(let s): return "AI: \(s.peer.detail) disconnected"
        case .aiAction(let name, let what): return "AI: \(name): \(what)"
        case .aiAsked(let q):   // never its words, nor the button's label
            return q.byOpen0 ? "AI: Open0 asked the person before \(q.peer.detail) pressed a sensitive button"
                : "AI: \(q.peer.detail) asked the person a question"
        case .approvalAnswered(let r, let by, let allow):
            let what: String
            switch r.kind {
            case .device: what = "\(r.from) using this Mac"
            case .aiAccess: what = "\(r.from) asking to \(r.scope.flatMap(AIScope.init(rawValue:))?.phrase ?? "use this Mac")"
            case .question: what = "a question from \(r.from)"
            }
            return "\(by) answered \(allow ? "yes" : "no") to \(what)"
        case .approvalClosed: return nil
        // Who, which way, how it ended and how long. Never pictures, sound or anything said.
        case .call(let e, let s):
            switch e {
            case .ringing(let invite): return "\(s.peerName) asked for a \(invite.video ? "video" : "voice") call"
            case .calling(let video): return "This Mac asked \(s.peerName) for a \(video ? "video" : "voice") call"
            case .started(let send, _): return "Call with \(s.peerName) started (this Mac's camera \(send ? "on" : "off"))"
            case .declined(let reason): return "Call with \(s.peerName) not answered (\(reason?.rawValue ?? "cancelled"))"
            case .ended(_, let byPeer, let seconds):
                return "Call with \(s.peerName) ended by \(byPeer ? s.peerName : "this Mac") after \(seconds)s"
            case .peerState: return nil
            }
        case .callAutoAnswered(let s, let video):
            return "Answered a call from \(s.peerName) automatically (camera \(video ? "on" : "off"))"
        }
    }

    private static func trim(_ url: URL) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
              size > maxBytes, let data = try? Data(contentsOf: url) else { return }
        let keep = data.suffix(maxBytes / 2)
        // Start at a line boundary so the first kept entry isn't a fragment.
        let trimmed = keep.firstIndex(of: 0x0A).map { keep[keep.index(after: $0)...] } ?? keep
        try? Data(trimmed).write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
