// SPDX-License-Identifier: Apache-2.0
// Byte streams (Tailcat or Tailscale/TCP) and the framed message channel on top.

import Foundation
import Network
import TailcatKit

/// A reliable, ordered byte stream. `receive()` returns empty Data at EOF.
public protocol ByteStream: AnyObject, Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close() async
}

// MARK: - Tailcat

public final class TailcatStream: ByteStream, @unchecked Sendable {
    public let connection: Connection
    /// Keeps the owning TailcatClient/Server alive for the stream's lifetime.
    private let owner: AnyObject?

    public init(_ connection: Connection, owner: AnyObject? = nil) {
        self.connection = connection
        self.owner = owner
    }

    public func send(_ data: Data) async throws {
        try await connection.send(data)
    }

    public func receive() async throws -> Data {
        try await connection.receive(maxLength: 256 * 1024)
    }

    public func close() async {
        await connection.close()
    }
}

// MARK: - TCP via Network.framework (used over Tailscale)

public final class NWStream: ByteStream, @unchecked Sendable {
    public let connection: NWConnection
    private static let queue = DispatchQueue(label: "porthole.nwstream")

    /// Wraps an already-started, ready connection (e.g. from NWListener after `start`).
    public init(_ connection: NWConnection) {
        self.connection = connection
    }

    public static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// Starts `connection` and waits until it is ready.
    public static func start(_ connection: NWConnection, timeout: TimeInterval = 10) async throws -> NWStream {
        let once = OnceFlag()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { cont.resume() }
                case .failed(let error):
                    if once.claim() { cont.resume(throwing: error) }
                case .waiting(let error):
                    // e.g. host unreachable on the tailnet; don't hang.
                    if once.claim() { connection.cancel(); cont.resume(throwing: error) }
                case .cancelled:
                    if once.claim() { cont.resume(throwing: WireError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if once.claim() {
                    connection.cancel()
                    cont.resume(throwing: WireError.unexpected("connect timed out"))
                }
            }
        }
        return NWStream(connection)
    }

    public static func connect(host: String, port: UInt16, timeout: TimeInterval = 10) async throws -> NWStream {
        guard let p = NWEndpoint.Port(rawValue: port) else { throw WireError.unexpected("bad port") }
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: tcpParameters())
        return try await start(c, timeout: timeout)
    }

    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    public func receive() async throws -> Data {
        // Cancelling (a timeout) must end the wait, or a silent peer holds it forever.
        try await withTaskCancellationHandler {
            try await receiveOnce()
        } onCancel: {
            connection.cancel()
        }
    }

    private func receiveOnce() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if let error {
                    cont.resume(throwing: error)
                } else {
                    // isComplete (EOF) or nothing more to read.
                    _ = isComplete
                    cont.resume(returning: Data())
                }
            }
        }
    }

    public func close() async {
        connection.cancel()
    }
}

/// Thread-safe "first caller wins" flag for one-shot continuations.
public final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    public init() {}
    public func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

// MARK: - Message channel

/// Framed messages over a ByteStream.
///
/// * Sends are queued and written by one writer task, so callers on any thread
///   can send without overlapping writes (TailcatKit forbids overlapping sends).
/// * The writer has two lanes. Pings, call signalling and call audio go in the urgent lane and are written
///   before anything waiting in the normal lane, so a voice packet doesn't wait behind a screen keyframe. A frame
///   already being written always finishes; order is kept within each lane (`MessageType.isUrgent`).
/// * Video frames are sent as "droppable": if the network falls behind, new
///   frames are dropped instead of building latency.
/// * Once the peer said `acceptsFragments` (`enableFragments`), a normal-lane frame bigger than `Fragment.size` is
///   written in pieces, and urgent messages go between them: voice no longer waits for a whole keyframe. A frame,
///   once started, is always written to its end (an encoded frame is never dropped).
/// * Call media has its own pending counts, so it never changes `pendingDroppable` (which the screen's
///   back-pressure reads), and the Mac's sound has its own too.
/// * `nextFrame()` must be called from a single reader at a time.
public final class MessageChannel: @unchecked Sendable {
    public let stream: ByteStream
    private var decoder = FrameDecoder()
    private var assembler = FragmentAssembler()
    /// Piece size for large normal-lane frames, once the peer reassembles them. Nil = whole frames.
    private var fragmentSize: Int?

    private enum Kind { case plain, droppable, sound, callAudio, callVideo, pointer }

    private struct Outgoing {
        let data: Data
        let kind: Kind
    }

    /// A FIFO that doesn't shift on every pop.
    private struct Lane {
        private var items: [Outgoing] = []
        private var head = 0
        var isEmpty: Bool { head == items.count }
        mutating func push(_ item: Outgoing) { items.append(item) }
        mutating func pop() -> Outgoing? {
            guard head < items.count else { return nil }
            let item = items[head]
            head += 1
            if head > 64, head * 2 > items.count { items.removeFirst(head); head = 0 }
            return item
        }
        /// Removes every waiting item that matches, returning them.
        mutating func removeAll(where match: (Outgoing) -> Bool) -> [Outgoing] {
            let waiting = items[head...]
            let gone = waiting.filter(match)
            guard !gone.isEmpty else { return [] }
            items = waiting.filter { !match($0) }
            head = 0
            return gone
        }
        /// Puts `item` in place of the newest one if both are of `kind`, returning the old one.
        mutating func replaceNewest(_ kind: Kind, with item: Outgoing) -> Outgoing? {
            guard !isEmpty, let last = items.last, last.kind == kind else { return nil }
            items[items.count - 1] = item
            return last
        }
        /// Removes the oldest item of `kind`, returning it.
        mutating func removeOldest(_ kind: Kind) -> Outgoing? {
            guard let i = items[head...].firstIndex(where: { $0.kind == kind }) else { return nil }
            return items.remove(at: i)
        }
    }

    private let lock = NSLock()
    private var urgent = Lane()
    private var normal = Lane()
    private var pending = 0
    private var pendingSound = 0
    private var pendingCallAudioCount = 0
    private var pendingCallVideoCount = 0
    private var queuedBytes = 0
    /// A peer that stops reading must not fill this device's memory.
    private static let maxQueuedBytes = 64 * 1024 * 1024
    private var closed = false
    private var finalized = false
    /// Wakes the writer; it then drains both lanes.
    private var wake: AsyncStream<Void>.Continuation?
    private var writer: Task<Void, Never>?

    /// Called once when the channel is torn down (write error, EOF handling, or `close()`).
    public var onClose: (@Sendable () -> Void)?

    /// `maxFrame` limits what the peer can send. Raise it once the peer is known.
    public init(_ stream: ByteStream, maxFrame: Int = Wire.maxFrameLength) {
        self.stream = stream
        decoder.limit = maxFrame
        var cont: AsyncStream<Void>.Continuation!
        let signals = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        self.wake = cont
        self.writer = Task { [stream] in
            var failed = false
            func write(_ data: Data) async {
                guard !failed else { return }
                do { try await stream.send(data) } catch { failed = true }
            }
            func drain() async {
                while !failed, let (item, fromUrgent) = self.next() {
                    let pieces = fromUrgent ? [item.data] : self.pieces(item.data)
                    for (i, piece) in pieces.enumerated() {
                        // Between pieces, everything urgent that is waiting.
                        if i > 0 {
                            while !failed, let u = self.nextUrgent() {
                                await write(u.data)
                                self.didSend(u)
                            }
                        }
                        await write(piece)
                    }
                    self.didSend(item)
                }
            }
            for await _ in signals {
                await drain()
                if failed { break }
            }
            // `close()` flushes what was queued before it.
            await drain()
            await self.finalize()
        }
    }

    /// Lets the peer send frames up to `Wire.maxFrameLength`. Safe from any thread: the reader applies it before
    /// its next frame.
    public func allowLargeFrames() { lock.withLock { largeFramesAllowed = true } }
    private var largeFramesAllowed = false

    /// Answers a ping, unless it is suspiciously large.
    public func pong(_ ping: Frame) {
        if ping.payload.count <= Wire.maxPing { send(.pong, ping.payload) }
    }

    private func next() -> (Outgoing, urgent: Bool)? {
        lock.lock(); defer { lock.unlock() }
        if let u = urgent.pop() { return (u, true) }
        return normal.pop().map { ($0, false) }
    }

    private func nextUrgent() -> Outgoing? {
        lock.lock(); defer { lock.unlock() }
        return urgent.pop()
    }

    private func pieces(_ data: Data) -> [Data] {
        guard let size = lock.withLock({ fragmentSize }), data.count > 5 + size else { return [data] }
        return Fragment.split(data, size: size)
    }

    /// The peer said `acceptsFragments`: from now on, large frames go in pieces of `size` bytes.
    public func enableFragments(size: Int = Fragment.size) {
        lock.withLock { fragmentSize = max(size, 1024) }
    }

    private func didSend(_ item: Outgoing) {
        lock.lock()
        queuedBytes -= item.data.count
        switch item.kind {
        case .plain, .pointer: break
        case .droppable: pending -= 1
        case .sound: pendingSound -= 1
        case .callAudio: pendingCallAudioCount -= 1
        case .callVideo: pendingCallVideoCount -= 1
        }
        lock.unlock()
    }

    /// A call ended: call media still waiting in either lane belongs to it and is dropped, so none of it can reach
    /// the next call. A frame already being written finishes (the peer drops it: no call is live).
    public func dropQueuedCallMedia() {
        let media: Set<UInt8> = [MessageType.callVideoFormat, .callVideoFrame, .callKeyframe, .callAudioFormat, .callAudioPacket]
            .reduce(into: []) { $0.insert($1.rawValue) }
        lock.lock()
        for item in urgent.removeAll(where: { $0.data.count > 4 && media.contains($0.data[$0.data.startIndex + 4]) })
            + normal.removeAll(where: { $0.data.count > 4 && media.contains($0.data[$0.data.startIndex + 4]) }) {
            queuedBytes -= item.data.count
            switch item.kind {
            case .callAudio: pendingCallAudioCount -= 1
            case .callVideo: pendingCallVideoCount -= 1
            default: break
            }
        }
        lock.unlock()
    }

    /// Call with `lock` held. Returns the wake-up to call once unlocked.
    private func enqueue(_ type: MessageType, _ item: Outgoing) -> AsyncStream<Void>.Continuation? {
        queuedBytes += item.data.count
        if type.isUrgent { urgent.push(item) } else { normal.push(item) }
        return wake
    }

    /// Sound that would arrive late isn't sent. Counted apart from video, so neither starves the other.
    @discardableResult
    public func sendSound(_ payload: Data, maxPending: Int = 12) -> Bool {
        lock.lock()
        let data = Wire.encode(.audioPacket, payload)
        guard !closed, pendingSound < maxPending, queuedBytes + data.count <= Self.maxQueuedBytes else { lock.unlock(); return false }
        pendingSound += 1
        let w = enqueue(.audioPacket, Outgoing(data: data, kind: .sound))
        lock.unlock()
        w?.yield()
        return true
    }

    /// One call audio packet, in the urgent lane. When `maxPending` are already waiting, the oldest is dropped:
    /// late voice is worse than a gap, which the receiver's jitter buffer covers.
    @discardableResult
    public func sendCallAudio(_ payload: Data, maxPending: Int = 6) -> Bool {
        lock.lock()
        let data = Wire.encode(.callAudioPacket, payload)
        guard !closed, queuedBytes + data.count <= Self.maxQueuedBytes else { lock.unlock(); return false }
        if pendingCallAudioCount >= max(maxPending, 1), let old = urgent.removeOldest(.callAudio) {
            pendingCallAudioCount -= 1
            queuedBytes -= old.data.count
        }
        pendingCallAudioCount += 1
        let w = enqueue(.callAudioPacket, Outgoing(data: data, kind: .callAudio))
        lock.unlock()
        w?.yield()
        return true
    }

    /// One encoded camera frame (`callVideoFrame`). Never refused for being behind: an encoded frame is never dropped.
    /// The camera encoder checks `pendingCallVideo` and skips *encoding* instead.
    @discardableResult
    public func sendCallVideo(_ payload: Data) -> Bool {
        lock.lock()
        let data = Wire.encode(.callVideoFrame, payload)
        guard !closed, queuedBytes + data.count <= Self.maxQueuedBytes else { lock.unlock(); return false }
        pendingCallVideoCount += 1
        let w = enqueue(.callVideoFrame, Outgoing(data: data, kind: .callVideo))
        lock.unlock()
        w?.yield()
        return true
    }

    /// Number of droppable (media) frames queued but not yet written. The host
    /// uses this to skip encoding new video frames when the network is behind.
    /// Call media is not counted here.
    public var pendingDroppable: Int {
        lock.lock(); defer { lock.unlock() }
        return pending
    }

    /// Camera frames queued but not yet written.
    public var pendingCallVideo: Int {
        lock.lock(); defer { lock.unlock() }
        return pendingCallVideoCount
    }

    /// Call audio packets queued but not yet written.
    public var pendingCallAudio: Int {
        lock.lock(); defer { lock.unlock() }
        return pendingCallAudioCount
    }

    /// Queues a frame. Returns false if the channel is closed, or if `droppable`
    /// and `maxPending` droppable frames are already waiting.
    @discardableResult
    public func send(_ type: MessageType, _ payload: Data = Data(), droppable: Bool = false, maxPending: Int = 2) -> Bool {
        lock.lock()
        if closed { lock.unlock(); return false }
        if droppable {
            if pending >= maxPending { lock.unlock(); return false }
            pending += 1
        }
        let data = Wire.encode(type, payload)
        guard queuedBytes + data.count <= Self.maxQueuedBytes else {
            if droppable { pending -= 1 }
            lock.unlock()
            close()
            return false
        }
        let w = enqueue(type, Outgoing(data: data, kind: droppable ? .droppable : .plain))
        lock.unlock()
        w?.yield()
        return true
    }

    @discardableResult
    public func send<T: Encodable>(_ type: MessageType, json value: T) -> Bool {
        guard let payload = try? JSONEncoder().encode(value) else { return false }
        return send(type, payload)
    }

    /// Input, in order. When the network is behind, a new pointer position replaces one that is still waiting right
    /// before it, so the pointer goes where the finger is now instead of retracing the way there. Clicks, keys and
    /// relative moves are never replaced.
    @discardableResult
    public func sendInput(_ event: InputEvent) -> Bool {
        guard case .pointerMove = event else { return send(.input, json: event) }
        guard let payload = try? JSONEncoder().encode(event) else { return false }
        let item = Outgoing(data: Wire.encode(.input, payload), kind: .pointer)
        lock.lock()
        guard !closed else { lock.unlock(); return false }
        if let old = normal.replaceNewest(.pointer, with: item) {
            queuedBytes += item.data.count - old.data.count
            lock.unlock()
            return true
        }
        guard queuedBytes + item.data.count <= Self.maxQueuedBytes else { lock.unlock(); close(); return false }
        let w = enqueue(.input, item)
        lock.unlock()
        w?.yield()
        return true
    }

    /// Reads the next frame. Throws `WireError.closed` at EOF.
    public func nextFrame() async throws -> Frame {
        while true {
            if lock.withLock({ largeFramesAllowed }) { decoder.limit = Wire.maxFrameLength }
            if let frame = try decoder.next() {
                guard frame.type == .fragment else { return frame }
                if let whole = try assembler.add(frame.payload, limit: decoder.limit) { return whole }
                continue
            }
            let chunk = try await stream.receive()
            if chunk.isEmpty { throw WireError.closed }
            decoder.append(chunk)
        }
    }

    /// Reads the next frame and requires it to be `type`.
    public func expect<T: Decodable>(_ type: MessageType, as: T.Type, timeout: Duration = .seconds(15)) async throws -> T {
        let frame = try await withTimeout(timeout) { try await self.nextFrame() }
        if frame.type == .refused, let r = try? frame.decodeJSON(Refused.self) {
            throw WireError.unexpected("refused: \(r.reason)")
        }
        guard frame.type == type else {
            throw WireError.unexpected("expected \(type), got \(frame.type)")
        }
        return try frame.decodeJSON(T.self)
    }

    /// Graceful close: frames already queued (e.g. a Refused message) are
    /// flushed first; the stream is force-closed after 2 s if the peer stalls.
    public func close() {
        lock.lock()
        closed = true
        let w = wake
        wake = nil
        lock.unlock()
        w?.finish()
        Task {
            try? await Task.sleep(for: .seconds(2))
            await self.finalize()
        }
    }

    private func finalize() async {
        lock.lock()
        if finalized { lock.unlock(); return }
        finalized = true
        closed = true
        let w = wake
        wake = nil
        lock.unlock()
        w?.finish()
        await stream.close()
        onClose?()
    }
}

/// Runs `body` with a deadline.
public func withTimeout<T: Sendable>(_ timeout: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw WireError.unexpected("timed out")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
