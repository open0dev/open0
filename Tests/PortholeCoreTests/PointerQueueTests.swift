// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import PortholeCore

/// Holds the first write until `open()`, like a network that is behind.
private final class SlowStream: ByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var written: [Data] = []
    private var isOpen = false
    private var waiting: CheckedContinuation<Void, Never>?

    var count: Int { lock.withLock { written.count } }
    var all: [Data] { lock.withLock { written } }

    func send(_ data: Data) async throws {
        lock.withLock { written.append(data) }
        await withCheckedContinuation { c in
            let go = lock.withLock { () -> Bool in
                if !isOpen { waiting = c }
                return isOpen
            }
            if go { c.resume() }
        }
    }
    func open() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            isOpen = true
            defer { waiting = nil }
            return waiting
        }
        w?.resume()
    }
    func receive() async throws -> Data { Data() }
    func close() async { open() }
}

final class PointerQueueTests: XCTestCase {
    private func wait(_ stream: SlowStream, for n: Int) async throws {
        for _ in 0..<500 where stream.count < n { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testWaitingMovesAreReplacedAndClicksKeepTheirPlace() async throws {
        let stream = SlowStream()
        let channel = MessageChannel(stream)
        channel.send(.ping)
        try await wait(stream, for: 1)          // that write is stuck now; everything below waits

        let down = InputEvent.button(.left, down: true, clickCount: 1)
        for i in 1...50 { channel.sendInput(.pointerMove(x: Double(i) / 100, y: 0)) }
        channel.sendInput(down)
        for i in 51...100 { channel.sendInput(.pointerMove(x: Double(i) / 100, y: 0)) }
        channel.sendInput(.pointerDelta(dx: 1, dy: 0))
        channel.sendInput(.pointerDelta(dx: 2, dy: 0))
        stream.open()
        try await wait(stream, for: 6)

        var decoder = FrameDecoder()
        stream.all.dropFirst().forEach { decoder.append($0) }
        var got: [InputEvent] = []
        while let f = try decoder.next() { got.append(try f.decodeJSON(InputEvent.self)) }
        XCTAssertEqual(got, [.pointerMove(x: 0.5, y: 0), down, .pointerMove(x: 1, y: 0), .pointerDelta(dx: 1, dy: 0), .pointerDelta(dx: 2, dy: 0)])
        channel.close()
    }
}
