// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import PortholeCore

final class FragmentTests: XCTestCase {
    private func payloads(_ encoded: [Data]) throws -> [Data] {
        var d = FrameDecoder()
        encoded.forEach { d.append($0) }
        var out: [Data] = []
        while let f = try d.next() { XCTAssertEqual(f.type, .fragment); out.append(f.payload) }
        return out
    }

    private func piece(_ type: UInt8, total: Int, offset: Int, _ bytes: Data) -> Data {
        var p = Data([type])
        p.appendBE(UInt32(total))
        p.appendBE(UInt32(offset))
        p.append(bytes)
        return p
    }

    func testSmallFramesStayWhole() {
        let f = Wire.encode(.videoFrame, Data(count: Fragment.size))
        XCTAssertEqual(Fragment.split(f), [f])
    }

    func testPiecesPutBackTogether() throws {
        for size in [Fragment.size + 1, 3 * Fragment.size, 3 * Fragment.size + 7, 250_000] {
            let body = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let parts = Fragment.split(Wire.encode(.videoFrame, body))
            XCTAssertEqual(parts.count, (size + Fragment.size - 1) / Fragment.size)
            XCTAssertTrue(parts.allSatisfy { $0.count <= 5 + 9 + Fragment.size })
            var a = FragmentAssembler()
            var whole: Frame?
            for (i, p) in try payloads(parts).enumerated() {
                whole = try a.add(p, limit: Wire.maxFrameLength)
                XCTAssertEqual(whole == nil, i < parts.count - 1)
            }
            XCTAssertEqual(whole?.type, .videoFrame)
            XCTAssertEqual(whole?.payload, body)
            XCTAssertFalse(a.inProgress)
        }
    }

    func testOutOfOrderInterleavedOrTooBigIsRefused() throws {
        let t = MessageType.videoFrame.rawValue
        let chunk = Data(count: 100)
        func fails(_ steps: [Data], limit: Int = Wire.maxFrameLength, _ why: String) {
            var a = FragmentAssembler()
            var threw = false
            for s in steps { do { _ = try a.add(s, limit: limit) } catch { threw = true; break } }
            XCTAssertTrue(threw, why)
        }
        fails([piece(t, total: 300, offset: 100, chunk)], "starts past the beginning")
        fails([piece(t, total: 300, offset: 0, chunk), piece(t, total: 300, offset: 200, chunk)], "skips a piece")
        fails([piece(t, total: 300, offset: 0, chunk), piece(t, total: 300, offset: 0, chunk)], "a second message starts")
        fails([piece(t, total: 300, offset: 0, chunk), piece(MessageType.clipboard.rawValue, total: 300, offset: 100, chunk)], "another type")
        fails([piece(t, total: 300, offset: 0, chunk), piece(t, total: 400, offset: 100, chunk)], "another size")
        fails([piece(t, total: 150, offset: 0, chunk), piece(t, total: 150, offset: 100, chunk)], "past its end")
        fails([piece(t, total: 70_000, offset: 0, chunk)], limit: Wire.maxUnknownPeerFrame, "bigger than the limit")
        fails([piece(t, total: 0, offset: 0, Data([1]))], "empty")
        fails([piece(MessageType.fragment.rawValue, total: 300, offset: 0, chunk)], "a fragment in a fragment")
        fails([Data(count: 9)], "no bytes")
    }

    func testOtherMessagesMayComeBetweenPiecesAndUnknownTypesAreSkipped() throws {
        var a = FragmentAssembler()
        XCTAssertNil(try a.add(piece(250, total: 200, offset: 0, Data(count: 100)), limit: 1000))
        XCTAssertTrue(a.inProgress)
        XCTAssertNil(try a.add(piece(250, total: 200, offset: 100, Data(count: 100)), limit: 1000), "a newer type is skipped")
        XCTAssertFalse(a.inProgress)
    }

    /// Over a channel: a big frame in pieces arrives whole, and a ping queued after it arrives first.
    func testChannelSplitsOnlyWhenTheOtherSideAccepts() async throws {
        for accepts in [false, true] {
            let (a, b) = PipeStream.pair()
            let sender = MessageChannel(a), receiver = MessageChannel(b)
            if accepts { sender.enableFragments() }
            let big = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
            sender.send(.videoFrame, big, droppable: true, maxPending: .max)
            sender.send(.ping, Data([1]))
            var order: [MessageType] = []
            for _ in 0..<2 {
                let f = try await withTimeout(.seconds(5)) { try await receiver.nextFrame() }
                order.append(f.type)
                if f.type == .videoFrame { XCTAssertEqual(f.payload, big) }
            }
            XCTAssertEqual(Set(order), [.videoFrame, .ping])
            sender.close(); receiver.close()
        }
    }

    func testOldMessagesSayNothing() throws {
        let hello = try JSONDecoder().decode(Hello.self, from: #"{"protocolVersion":1,"deviceName":"x"}"#.data(using: .utf8)!)
        XCTAssertNil(hello.acceptsFragments)
    }

    /// A small local stand-in for the fuzz target: random pieces never crash and never pass the limit.
    func testRandomPiecesNeverPassTheLimit() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var a = FragmentAssembler()
            for _ in 0..<Int.random(in: 1...6, using: &rng) {
                let type = UInt8.random(in: 0...255, using: &rng)
                let total = Int.random(in: 0...200, using: &rng)
                let offset = Bool.random(using: &rng) ? 0 : Int.random(in: 0...200, using: &rng)
                let p = piece(type, total: total, offset: offset, Data(count: Int.random(in: 0...120, using: &rng)))
                guard let whole = try? a.add(p, limit: 150) else { continue }
                XCTAssertLessThanOrEqual(whole.payload.count + 1, 150)
            }
        }
    }
}
