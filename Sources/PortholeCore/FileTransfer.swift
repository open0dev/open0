// SPDX-License-Identifier: Apache-2.0
// Files over a session, in either direction. The receiver acknowledges what it has written,
// and the sender never has more than a window in flight, so video and input keep moving.

import Foundation

public struct FileOffer: Codable, Sendable, Equatable {
    public var id: UInt32
    public var name: String
    public var size: Int64
    public init(id: UInt32, name: String, size: Int64) {
        self.id = id
        self.name = name
        self.size = size
    }
}

public struct FileAnswer: Codable, Sendable, Equatable {
    public var id: UInt32
    public var ok: Bool
    /// Who sent the file this is about: the sender cancels, the receiver accepts or refuses.
    public var fromSender: Bool
    public var reason: String?
    public init(id: UInt32, ok: Bool, fromSender: Bool, reason: String? = nil) {
        self.id = id
        self.ok = ok
        self.fromSender = fromSender
        self.reason = reason
    }
}

public struct FileAck: Codable, Sendable, Equatable {
    public var id: UInt32
    public var written: Int64
    public init(id: UInt32, written: Int64) {
        self.id = id
        self.written = written
    }
}

public enum FileName {
    /// A name that stays inside its folder and isn't hidden, whatever the other side sent.
    public static func safe(_ raw: String) -> String {
        var s = String(raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || "/:\\".unicodeScalars.contains($0) || isBidi($0) ? "_" : Character($0) })
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.utf8.count > 200 {
            let ext = (s as NSString).pathExtension
            let keep = ext.isEmpty || ext.utf8.count > 20 ? "" : "." + ext
            var base = keep.isEmpty ? s : (s as NSString).deletingPathExtension
            while base.utf8.count + keep.utf8.count > 200 { base.removeLast() }
            s = base + keep
        }
        return s.isEmpty ? "File" : s
    }

    /// Marks that show a name in another order than it is, such as "gpj.exe" as "exe.jpg".
    private static func isBidi(_ u: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(u.value) || (0x2066...0x2069).contains(u.value) || u.value == 0x200E || u.value == 0x200F
    }

    /// "Report.pdf", then "Report 2.pdf".
    public static func numbered(_ name: String, _ n: Int) -> String {
        guard n > 1 else { return name }
        let ext = (name as NSString).pathExtension, base = (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(name) \(n)" : "\(base) \(n).\(ext)"
    }
}

/// Both ends of a session use one of these. Frames must be handed over in order.
public final class FileTransfers: @unchecked Sendable {
    public struct Progress: Sendable, Equatable {
        public var name: String
        public var sending: Bool
        public var done: Int64
        public var size: Int64
    }
    public enum Event: Sendable, Equatable {
        case progress(Progress)
        case received(URL)
        case sent(String)
        case failed(String, String)         // name, reason
    }

    public static let chunk = 32 * 1024
    public static let window: Int64 = 256 * 1024
    public static let maxFile: Int64 = 4 << 30

    private struct Sending {
        var id: UInt32, name: String, size: Int64, handle: FileHandle, scoped: URL?
        var sent: Int64 = 0, acked: Int64 = 0, accepted = false
    }
    private struct Receiving {
        var id: UInt32, name: String, size: Int64, handle: FileHandle, temp: URL, folder: URL
        var written: Int64 = 0
    }

    /// Called on an internal queue.
    public var onEvent: (@Sendable (Event) -> Void)?
    /// Where an offered file goes, or throws the reason it is refused.
    public var destination: @Sendable (FileOffer) throws -> URL = { _ in throw WireError.unexpected("Files aren't accepted.") }
    /// Checked for every piece, so sharing can end in the middle of a file.
    public var allowed: @Sendable () -> Bool = { true }
    /// A file that was asked for but couldn't be offered: name, reason.
    public var onUnsendable: (@Sendable (String, String) -> Void)?
    /// Called before a finished file gets its name.
    public var prepare: @Sendable (URL) -> Void = { _ in }

    /// Not `.utility`: someone picked these files and is watching them go. The same session streams the
    /// screen at `.userInteractive`, and a busy device runs a utility queue seconds late, so every hop of
    /// an offer, answer or ack stalled while the picture kept moving.
    private let queue = DispatchQueue(label: "porthole.files", qos: .userInitiated)
    private let send: @Sendable (MessageType, Data) -> Bool
    /// What an honest sender can have under way: a window of data and some small messages.
    private static let maxWaiting = 256, maxControl = 8 * 1024
    private let waitLock = NSLock()
    private var waitingFrames = 0, waitingBytes = 0, overrun = false
    private var nextID: UInt32 = 1
    private var waiting: [URL] = []
    private var out: Sending?
    private var into: Receiving?
    private var closed = false

    public init(send: @escaping @Sendable (MessageType, Data) -> Bool) { self.send = send }

    public convenience init(channel: MessageChannel) {
        self.init { [weak channel] in channel?.send($0, $1) ?? false }
    }

    private func sendJSON<T: Encodable>(_ type: MessageType, _ v: T) {
        if let d = try? JSONEncoder().encode(v) { _ = send(type, d) }
    }

    // MARK: Out

    public func send(_ urls: [URL]) {
        queue.async {
            guard !self.closed else { return }
            self.waiting += urls.prefix(max(0, 100 - self.waiting.count))
            self.startNext()
        }
    }

    public func cancel() {
        queue.async {
            self.waiting.removeAll()
            if let o = self.out {
                self.sendJSON(.fileAnswer, FileAnswer(id: o.id, ok: false, fromSender: true, reason: "Cancelled."))
                self.endSending(.failed(o.name, "Cancelled."))
            }
            if let i = self.into {
                self.sendJSON(.fileAnswer, FileAnswer(id: i.id, ok: false, fromSender: false, reason: "Cancelled."))
                self.endReceiving(.failed(i.name, "Cancelled."))
            }
        }
    }

    /// The session ended: nothing half-written stays behind.
    public func close() {
        queue.sync {
            guard !closed else { return }
            closed = true
            waiting.removeAll()
            if let o = out { endSending(.failed(o.name, "The connection ended.")) }
            if let i = into { endReceiving(.failed(i.name, "The connection ended.")) }
        }
    }

    /// For tests: waits for what was handed over.
    func settle() { queue.sync {} }

    private func startNext() {
        while out == nil, !closed, !waiting.isEmpty {
            let url = waiting.removeFirst()
            let name = url.lastPathComponent
            guard allowed() else { waiting.removeAll(); onEvent?(.failed(name, "Sharing ended.")); return }
            let scoped = url.startAccessingSecurityScopedResource() ? url : nil
            do {
                let v = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard v.isRegularFile == true else { throw WireError.unexpected("Folders can't be sent. Compress it first.") }
                let size = Int64(v.fileSize ?? 0)
                guard size <= Self.maxFile else { throw WireError.unexpected("It is larger than 4 GB.") }
                let o = Sending(id: nextID, name: name, size: size, handle: try FileHandle(forReadingFrom: url), scoped: scoped)
                nextID += 1
                out = o
                onEvent?(.progress(Progress(name: name, sending: true, done: 0, size: size)))
                sendJSON(.fileOffer, FileOffer(id: o.id, name: name, size: size))
            } catch {
                scoped?.stopAccessingSecurityScopedResource()
                onEvent?(.failed(name, Self.text(error)))
                onUnsendable?(name, Self.text(error))
            }
        }
    }

    private func pump() {
        guard var o = out, o.accepted else { return }
        do {
            guard allowed() else { waiting.removeAll(); throw WireError.unexpected("Sharing ended.") }
            while o.sent < o.size, o.sent - o.acked < Self.window {
                guard let d = try o.handle.read(upToCount: Int(min(Int64(Self.chunk), o.size - o.sent))), !d.isEmpty else {
                    throw WireError.unexpected("The file changed while it was sent.")
                }
                var payload = Data(capacity: 4 + d.count)
                payload.appendBE(o.id)
                payload.append(d)
                guard send(.fileData, payload) else { throw WireError.unexpected("The connection ended.") }
                o.sent += Int64(d.count)
            }
            out = o
        } catch {
            sendJSON(.fileAnswer, FileAnswer(id: o.id, ok: false, fromSender: true, reason: Self.text(error)))
            endSending(.failed(o.name, Self.text(error)))
        }
    }

    private func endSending(_ event: Event) {
        try? out?.handle.close()
        out?.scoped?.stopAccessingSecurityScopedResource()
        out = nil
        onEvent?(event)
        startNext()
    }

    // MARK: In

    public func handle(_ frame: Frame) {
        // Off the reader, because disks can be slow.
        let size = frame.payload.count
        let fits = size <= (frame.type == .fileData ? Self.chunk + 4 : Self.maxControl) && waitLock.withLock {
            guard waitingFrames < Self.maxWaiting, waitingBytes + size <= 4 * Int(Self.window) else { return false }
            waitingFrames += 1
            waitingBytes += size
            return true
        }
        guard fits else {
            // The sender ignores the limits. Not queued per frame: one flag is enough.
            let first = waitLock.withLock { () -> Bool in defer { overrun = true }; return !overrun }
            if first {
                queue.async { [self] in
                    waitLock.withLock { overrun = false }
                    guard !closed, let i = into else { return }
                    sendJSON(.fileAnswer, FileAnswer(id: i.id, ok: false, fromSender: false, reason: "Too much at once."))
                    endReceiving(.failed(i.name, "Too much at once."))
                }
            }
            return
        }
        queue.async { [self] in
            defer { waitLock.withLock { waitingFrames -= 1; waitingBytes -= size } }
            guard !closed else { return }
            switch frame.type {
            case .fileOffer: if let o = try? frame.decodeJSON(FileOffer.self) { offered(o) }
            case .fileAnswer: if let a = try? frame.decodeJSON(FileAnswer.self) { answered(a) }
            case .fileAck: if let a = try? frame.decodeJSON(FileAck.self) { acked(a) }
            case .fileData: received(frame.payload)
            default: break
            }
        }
    }

    private func answered(_ a: FileAnswer) {
        if a.fromSender {
            guard let i = into, i.id == a.id, !a.ok else { return }
            endReceiving(.failed(i.name, Self.trim(a.reason)))
        } else {
            guard let o = out, o.id == a.id else { return }
            if a.ok {
                guard !o.accepted else { return }
                out?.accepted = true
                pump()
            } else {
                if a.reason == "Cancelled." { waiting.removeAll() }          // the rest too
                endSending(.failed(o.name, Self.trim(a.reason)))
            }
        }
    }

    private func acked(_ a: FileAck) {
        guard let o = out, o.id == a.id, o.accepted, a.written >= o.acked, a.written <= o.sent else { return }
        out?.acked = a.written
        onEvent?(.progress(Progress(name: o.name, sending: true, done: a.written, size: o.size)))
        if a.written == o.size { endSending(.sent(o.name)) } else { pump() }
    }

    private func offered(_ o: FileOffer) {
        func refuse(_ why: String) { sendJSON(.fileAnswer, FileAnswer(id: o.id, ok: false, fromSender: false, reason: why)) }
        guard into == nil else { return refuse("Another file is on its way.") }
        guard o.size >= 0, o.size <= Self.maxFile else { return refuse("It is larger than 4 GB.") }
        do {
            let folder = try destination(o)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            if let free, free > 0, o.size > free - 200_000_000 { return refuse("There isn't enough space.") }
            let temp = folder.appendingPathComponent(".porthole-\(UUID().uuidString).part")
            let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return refuse("The file can't be saved there.") }
            into = Receiving(id: o.id, name: FileName.safe(o.name), size: o.size, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true),
                             temp: temp, folder: folder)
            sendJSON(.fileAnswer, FileAnswer(id: o.id, ok: true, fromSender: false))
            onEvent?(.progress(Progress(name: into!.name, sending: false, done: 0, size: o.size)))
            if o.size == 0 { finish() }
        } catch {
            refuse(Self.text(error))
        }
    }

    private func received(_ payload: Data) {
        guard payload.count > 4, let i = into else { return }
        let id = payload.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard id == i.id else { return }
        let body = payload.dropFirst(4)
        do {
            guard allowed() else { throw WireError.unexpected("Sharing ended.") }
            guard i.written + Int64(body.count) <= i.size else { throw WireError.unexpected("The file is larger than it said.") }
            try i.handle.write(contentsOf: body)
            into!.written += Int64(body.count)
            if into!.written == i.size { return finish() }
            sendJSON(.fileAck, FileAck(id: id, written: into!.written))
            onEvent?(.progress(Progress(name: i.name, sending: false, done: into!.written, size: i.size)))
        } catch {
            let why = (error as? WireError).map(Self.text) ?? "The file couldn't be saved."
            sendJSON(.fileAnswer, FileAnswer(id: id, ok: false, fromSender: false, reason: why))
            endReceiving(.failed(i.name, why))
        }
    }

    private func finish() {
        guard let i = into else { return }
        do {
            try i.handle.close()
            prepare(i.temp)
            for n in 1...500 {
                let url = i.folder.appendingPathComponent(FileName.numbered(i.name, n))
                // Never replaces a file, and never follows a link.
                if renamex_np(i.temp.path, url.path, UInt32(RENAME_EXCL)) == 0 {
                    into = nil
                    chmod(url.path, 0o644)
                    sendJSON(.fileAck, FileAck(id: i.id, written: i.size))
                    onEvent?(.received(url))
                    return
                }
                guard errno == EEXIST else { break }
            }
            throw WireError.unexpected("The file couldn't be saved.")
        } catch {
            sendJSON(.fileAnswer, FileAnswer(id: i.id, ok: false, fromSender: false, reason: "The file couldn't be saved."))
            endReceiving(.failed(i.name, "The file couldn't be saved."))
        }
    }

    private func endReceiving(_ event: Event) {
        guard let i = into else { return }
        into = nil
        try? i.handle.close()
        try? FileManager.default.removeItem(at: i.temp)
        onEvent?(event)
    }

    private static func trim(_ s: String?) -> String { String((s ?? "It wasn't accepted.").prefix(200)) }
    private static func text(_ e: Error) -> String {
        if case .unexpected(let t)? = e as? WireError { return t }
        return e.localizedDescription
    }
}
