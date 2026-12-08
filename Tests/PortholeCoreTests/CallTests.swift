// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import XCTest
@testable import PortholeCore

/// Records what the writer sends, in order. Each send takes `bytes / bytesPerSecond`, like a link with no buffer,
/// and the first send can be held until `release()`.
private final class SlowStream: ByteStream, @unchecked Sendable {
    let lock = NSLock()
    var sent: [(type: UInt8, at: TimeInterval)] = []
    let start = Date()
    let bytesPerSecond: Double
    private var gate: CheckedContinuation<Void, Never>?
    private var held: Bool
    private var released = false
    private(set) var sends = 0
    var started: Bool { lock.lock(); defer { lock.unlock() }; return sends > 0 }

    init(bytesPerSecond: Double = .infinity, holdFirst: Bool = false) {
        self.bytesPerSecond = bytesPerSecond
        self.held = holdFirst
    }

    func release() {
        lock.lock()
        released = true
        let g = gate
        gate = nil
        lock.unlock()
        g?.resume()
    }

    func send(_ data: Data) async throws {
        lock.lock()
        sends += 1
        let wait = held
        held = false
        let done = released
        lock.unlock()
        if wait, !done {
            await withCheckedContinuation { c in
                lock.lock()
                if released { lock.unlock(); c.resume() } else { gate = c; lock.unlock() }
            }
        }
        if bytesPerSecond.isFinite {
            try await Task.sleep(nanoseconds: UInt64(Double(data.count) / bytesPerSecond * 1e9))
        }
        lock.lock()
        sent.append((data[4], Date().timeIntervalSince(start)))
        lock.unlock()
    }
    func receive() async throws -> Data { try await Task.sleep(for: .seconds(3600)); return Data() }
    func close() async {}

    var types: [UInt8] { lock.lock(); defer { lock.unlock() }; return sent.map(\.type) }
    func time(of type: MessageType) -> TimeInterval? { lock.lock(); defer { lock.unlock() }; return sent.first { $0.type == type.rawValue }?.at }
}

private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
}

final class CallMessageTests: XCTestCase {
    func testCallTypesAreNewAndRoundTrip() throws {
        let types: [MessageType] = [.callInvite, .callAnswer, .callEnd, .callState, .callVideoFormat, .callVideoFrame,
                                    .callKeyframe, .callAudioFormat, .callAudioPacket]
        XCTAssertEqual(types.map(\.rawValue), Array(88...96))
        var stream = Data()
        for t in types { stream.append(Wire.encode(t, Data([t.rawValue]))) }
        var d = FrameDecoder()
        d.append(stream)
        var out: [Frame] = []
        while let f = try d.next() { out.append(f) }
        XCTAssertEqual(out.map(\.type), types)
    }

    func testJSONRoundTrips() throws {
        let invite = CallInvite(video: false, premium: true)
        XCTAssertTrue(invite.isValid)
        XCTAssertEqual(try JSONDecoder().decode(CallInvite.self, from: JSONEncoder().encode(invite)), invite)
        let answer = CallAnswer(id: invite.id, accept: false, reason: .noPermission)
        XCTAssertEqual(try JSONDecoder().decode(CallAnswer.self, from: JSONEncoder().encode(answer)), answer)
        // Older peers leave the new flags out.
        let hello = try JSONDecoder().decode(Hello.self, from: Data(#"{"protocolVersion":1,"deviceName":"x"}"#.utf8))
        XCTAssertNil(hello.acceptsCalls)
        XCTAssertFalse(CallInvite(id: Data([1, 2]), video: true).isValid)
    }

    func testAudioFormatCarriesACodec() throws {
        let f = CallAudioFormat(codec: .opus, format: AudioFormat(sampleRate: 48_000, channels: 1, framesPerPacket: 960, cookie: Data()))
        XCTAssertEqual(try CallAudioFormat(decoding: f.encoded()), f)
        XCTAssertThrowsError(try CallAudioFormat(decoding: Data([9]) + f.format.encoded()))
        XCTAssertThrowsError(try CallAudioFormat(decoding: Data()))
    }
}

final class CallMachineTests: XCTestCase {
    func testInviteAnswerEnd() {
        var caller = CallMachine(), callee = CallMachine()
        let invite = caller.invite(video: true)!
        XCTAssertNil(caller.invite(video: true), "one call per session")
        XCTAssertEqual(callee.received(invite), .ring)
        XCTAssertFalse(callee.accepts(.callAudioPacket), "no media before the answer")
        let answer = callee.answer(accept: true, video: false)!
        XCTAssertTrue(callee.isLive)
        XCTAssertEqual(caller.received(answer), .start)
        XCTAssertTrue(caller.accepts(.callVideoFrame))
        guard case .live(_, true, false, _) = caller.phase else { return XCTFail("\(caller.phase)") }
        let end = caller.end()!
        XCTAssertEqual(callee.received(end), .stop(.hungUp))
        XCTAssertFalse(callee.accepts(.callAudioPacket), "no media after the end")
        XCTAssertNil(caller.end())
    }

    func testSecondInviteIsBusy() {
        var m = CallMachine()
        let first = CallInvite(video: true)
        XCTAssertEqual(m.received(first), .ring)
        XCTAssertEqual(m.received(first), .none, "a repeat isn't busy")
        let second = CallInvite(video: true)
        XCTAssertEqual(m.received(second), .reply(CallAnswer(id: second.id, accept: false, reason: .busy)))
    }

    func testCrossedInvitesRingOnce() {
        var a = CallMachine(), b = CallMachine()
        let fromA = a.invite(video: true)!, fromB = b.invite(video: false)!
        let aWins = fromA.id.lexicographicallyPrecedes(fromB.id)
        let effectAtA = a.received(fromB), effectAtB = b.received(fromA)
        XCTAssertEqual(effectAtA, aWins ? .none : .ring)
        XCTAssertEqual(effectAtB, aWins ? .ring : .none)
        var (winner, loser) = aWins ? (a, b) : (b, a)
        let winnerInvite = aWins ? fromA : fromB
        guard case .ringing(let id, _, _, _) = loser.phase else { return XCTFail("\(loser.phase)") }
        XCTAssertEqual(id, winnerInvite.id)
        let answer = loser.answer(accept: true)!
        XCTAssertEqual(winner.received(answer), .start)
        XCTAssertTrue(winner.isLive && loser.isLive)
    }

    func testUnansweredInviteTimesOut() {
        var m = CallMachine()
        let t0 = Date()
        let invite = CallInvite(video: true)
        _ = m.received(invite, now: t0)
        XCTAssertEqual(m.tick(now: t0.addingTimeInterval(29)), .none)
        XCTAssertEqual(m.tick(now: t0.addingTimeInterval(30)), .reply(CallAnswer(id: invite.id, accept: false, reason: .timeout)))
        XCTAssertEqual(m.phase, .idle)
    }

    func testCancelledInviteAndStrangers() {
        var m = CallMachine()
        let invite = CallInvite(video: true)
        _ = m.received(invite)
        XCTAssertEqual(m.received(CallEnd(id: CallInvite.newID())), .none, "another call's end is ignored")
        XCTAssertEqual(m.received(CallEnd(id: invite.id)), .declined(nil))
        XCTAssertNil(m.answer(accept: true))
        var caller = CallMachine()
        _ = caller.invite(video: true)
        XCTAssertEqual(caller.received(CallAnswer(id: CallInvite.newID(), accept: true)), .none, "an answer to another id")
        XCTAssertFalse(caller.isLive)
    }

    func testCameraYieldsThenComesBack() {
        var b = CameraBudget(fps: 24, bitrate: 600_000)
        let t0 = Date()
        b.update(screenCutting: true, now: t0)
        XCTAssertEqual(b.currentFPS, 12)
        b.update(screenCutting: true, now: t0.addingTimeInterval(0.5))
        XCTAssertEqual(b.step, .halfRate, "one step per second at most")
        b.update(screenCutting: true, now: t0.addingTimeInterval(1))
        XCTAssertEqual(b.currentBitrate, 300_000)
        b.update(screenCutting: true, now: t0.addingTimeInterval(2))
        XCTAssertTrue(b.isPaused)
        b.update(screenCutting: false, now: t0.addingTimeInterval(3))
        b.update(screenCutting: false, now: t0.addingTimeInterval(5.9))
        XCTAssertTrue(b.isPaused, "needs 3 calm seconds")
        b.update(screenCutting: false, now: t0.addingTimeInterval(6))
        XCTAssertEqual(b.step, .halfBitrate)
    }
}

final class TwoLaneChannelTests: XCTestCase {
    func testUrgentLaneGoesFirstButTheFrameInFlightFinishes() async {
        let s = SlowStream(holdFirst: true)
        let ch = MessageChannel(s)
        ch.send(.videoFrame, Data(count: 1000), droppable: true, maxPending: .max)    // in flight, held
        await waitUntil { s.started }
        ch.send(.videoFrame, Data(count: 1000), droppable: true, maxPending: .max)
        ch.send(.fileData, Data(count: 1000))
        ch.sendCallAudio(Data([1]))
        ch.send(.ping, Data("{}".utf8))
        s.release()
        await waitUntil { s.types.count == 5 }
        XCTAssertEqual(s.types, [33, 96, 16, 33, 75].map(UInt8.init))
    }

    func testOrderIsKeptWithinALane() async {
        let s = SlowStream()
        let ch = MessageChannel(s)
        ch.send(.terminalData, Data([1]))
        ch.send(.terminalExit, Data("{}".utf8))
        ch.send(.callVideoFormat, Data([2]))
        ch.sendCallVideo(Data([3]))
        await waitUntil { s.types.count == 4 }
        XCTAssertEqual(s.types, [64, 67, 92, 93].map(UInt8.init), "an exit never passes the output before it")
    }

    func testCallMediaNeverTouchesTheScreensCount() async {
        let s = SlowStream(holdFirst: true)
        let ch = MessageChannel(s)
        ch.send(.ping)
        await waitUntil { s.started }
        for _ in 0..<3 { ch.sendCallVideo(Data(count: 10)) }
        ch.sendCallAudio(Data([1]))
        XCTAssertEqual(ch.pendingDroppable, 0)
        XCTAssertEqual(ch.pendingCallVideo, 3)
        XCTAssertEqual(ch.pendingCallAudio, 1)
        s.release()
        await waitUntil { ch.pendingCallVideo == 0 && ch.pendingCallAudio == 0 }
        XCTAssertEqual(ch.pendingCallVideo, 0, "every encoded camera frame is sent")
    }

    func testLateCallAudioDropsTheOldest() async {
        let s = SlowStream(holdFirst: true)
        let ch = MessageChannel(s)
        ch.send(.ping)
        await waitUntil { s.started }
        for i in 0..<10 { XCTAssertTrue(ch.sendCallAudio(Data([UInt8(i)]))) }
        XCTAssertEqual(ch.pendingCallAudio, 6)
        s.release()
        await waitUntil { s.types.count == 7 }
        XCTAssertEqual(s.types.count, 7)
    }

    /// Messages that existed before the urgent lane keep their order: Command-V never passes the clipboard sent
    /// before it (even in fragments), and input never passes a display choice, an unlock or file chunks.
    func testExistingMessagesKeepTheirOrderAcrossLanes() async {
        for before in [MessageType.clipboard, .selectDisplay, .unlock, .fileData, .audio, .terminalData] {
            for after in [MessageType.input, .requestKeyframe, .quality] {
                XCTAssertEqual(before.isUrgent, after.isUrgent, "\(after) must not pass \(before)")
            }
        }
        let s = SlowStream(holdFirst: true)
        let ch = MessageChannel(s)
        ch.enableFragments()
        ch.send(.ping)
        await waitUntil { s.started }
        ch.send(.clipboard, Data(count: 40_000))        // a picture: three pieces
        ch.send(.input, Data("{}".utf8))
        ch.send(.requestKeyframe)
        s.release()
        await waitUntil { s.types.count == 6 }
        XCTAssertEqual(s.types, [16, 97, 97, 97, 48, 34].map(UInt8.init))
    }

    /// Media of an ended call still waiting is dropped, so none of it reaches the next call. The rest stays.
    func testEndingACallDropsItsQueuedMedia() async {
        let s = SlowStream(holdFirst: true)
        let ch = MessageChannel(s)
        ch.send(.ping)
        await waitUntil { s.started }
        ch.send(.callVideoFormat, Data([1]))
        ch.sendCallVideo(Data(count: 10))
        ch.send(.terminalData, Data([2]))
        ch.sendCallAudio(Data([3]))
        ch.dropQueuedCallMedia()
        XCTAssertEqual(ch.pendingCallVideo, 0)
        ch.send(.callEnd, Data("{}".utf8))
        s.release()
        await waitUntil { s.types.count == 3 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(s.types, [16, 90, 64].map(UInt8.init))
    }

    func testCloseFlushesBothLanes() async {
        let s = SlowStream()
        let ch = MessageChannel(s)
        ch.send(.videoFrame, Data(count: 10), droppable: true, maxPending: .max)
        ch.send(.callEnd, Data("{}".utf8))
        ch.send(.refused, Data("{}".utf8))
        ch.close()
        XCTAssertFalse(ch.send(.ping))
        await waitUntil { s.types.count == 3 }
        XCTAssertEqual(Set(s.types), [33, 90, 7])
    }

    /// The spike measurement (docs/SPIKE.md, "Video calls"): how long a voice packet waits when it is queued behind a
    /// screen keyframe on a slow link. The Mac's sound (`sendSound`) still uses the normal lane, as every message did
    /// before the urgent lane, so it stands in for the old single-lane writer.
    func testVoiceDelayBehindAKeyframe() async {
        // 2 Mbit/s; a 250 KB keyframe is being written, two 20 KB P-frames wait behind it.
        let rate = 250_000.0
        var delays: [TimeInterval] = []
        for (name, urgent, pieces) in [("one lane", false, false), ("two lanes", true, false), ("two lanes, fragments", true, true)] {
            let s = SlowStream(bytesPerSecond: rate)
            let ch = MessageChannel(s)
            if pieces { ch.enableFragments() }
            ch.send(.videoFrame, Data(count: 250_000), droppable: true, maxPending: .max)
            try? await Task.sleep(for: .milliseconds(100))       // the keyframe is now in flight
            ch.send(.videoFrame, Data(count: 20_000), droppable: true, maxPending: .max)
            ch.send(.videoFrame, Data(count: 20_000), droppable: true, maxPending: .max)
            let queued = Date().timeIntervalSince(s.start)
            if urgent { ch.sendCallAudio(Data(count: 80)) } else { ch.sendSound(Data(count: 80)) }
            let type: MessageType = urgent ? .callAudioPacket : .audioPacket
            await waitUntil { s.time(of: type) != nil }
            let waited = (s.time(of: type) ?? 99) - queued
            print("voice delay, \(name): \(Int(waited * 1000)) ms")
            delays.append(waited)
        }
        // The two P-frames (160 ms at this rate) are skipped; the keyframe in flight is not.
        XCTAssertLessThan(delays[1], delays[0] - 0.1)
        // With fragments, voice waits at most for the 16 KB piece in flight (65 ms at this rate), not the keyframe.
        XCTAssertLessThan(delays[2], 0.2)
        XCTAssertLessThan(delays[2], delays[1] / 3)
    }
}

private final class Events: @unchecked Sendable {
    let lock = NSLock()
    var list: [CallLink.Event] = []
    var media = 0
    func add(_ e: CallLink.Event) { lock.withLock { list.append(e) } }
    var all: [CallLink.Event] { lock.withLock { list } }
    var mediaCount: Int { lock.withLock { media } }
}

final class CallLinkTests: XCTestCase {
    /// Two links over a pipe, each reading its own end.
    private func pair(acceptsA: Bool = true, acceptsB: Bool = true) -> (CallLink, Events, CallLink, Events, [Task<Void, Never>]) {
        let (s1, s2) = PipeStream.pair()
        let c1 = MessageChannel(s1), c2 = MessageChannel(s2)
        let a = CallLink(channel: c1, peerAccepts: acceptsB), b = CallLink(channel: c2, peerAccepts: acceptsA)
        let ea = Events(), eb = Events()
        a.onEvent = { ea.add($0) }
        b.onEvent = { eb.add($0) }
        a.onMedia = { _ in ea.lock.withLock { ea.media += 1 } }
        b.onMedia = { _ in eb.lock.withLock { eb.media += 1 } }
        let readers = [(c1, a), (c2, b)].map { ch, link in
            Task { while let f = try? await ch.nextFrame() { link.handle(f) } }
        }
        return (a, ea, b, eb, readers)
    }

    func testAFullCall() async {
        let (a, ea, b, eb, readers) = pair()
        defer { readers.forEach { $0.cancel() } }
        a.sendAudioPacket(Data([1]))                         // before any call: not sent
        XCTAssertTrue(a.invite(video: true, premium: true))
        await waitUntil { !eb.all.isEmpty }
        guard case .ringing(let invite) = eb.all.first else { return XCTFail("\(eb.all)") }
        XCTAssertEqual(invite.premium, true)
        b.answer(accept: true, video: false)
        await waitUntil { a.isLive }
        XCTAssertTrue(ea.all.contains(.started(sendVideo: true, peerVideo: false)))
        XCTAssertTrue(eb.all.contains(.started(sendVideo: false, peerVideo: true)))
        a.sendAudioPacket(Data([2]))
        a.sendVideoFrame(VideoFrame(ptsMicros: 1, isKeyframe: true, sample: Data([0, 0, 0, 1, 5])))
        await waitUntil { eb.mediaCount == 2 }
        XCTAssertEqual(eb.mediaCount, 2)
        b.end()
        await waitUntil { !a.isLive }
        XCTAssertTrue(ea.all.contains { if case .ended(.hungUp, true, _) = $0 { return true } else { return false } })
        a.sendAudioPacket(Data([3]))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(eb.mediaCount, 2, "nothing after the end")
    }

    func testNoInviteToASideThatCantTakeCalls() {
        let (a, _, _, _, readers) = pair(acceptsB: false)
        defer { readers.forEach { $0.cancel() } }
        XCTAssertFalse(a.invite(video: true))
    }

    /// A side that didn't say `acceptsCalls` can't ring us either: its call frames are read and ignored.
    func testCallFramesFromASideThatCantTakeCallsAreIgnored() throws {
        let (s1, _) = PipeStream.pair()
        let link = CallLink(channel: MessageChannel(s1), peerAccepts: false)
        let events = Events()
        link.onEvent = { events.add($0) }
        let invite = try JSONEncoder().encode(CallInvite(video: true))
        XCTAssertTrue(link.handle(Frame(type: .callInvite, payload: invite)))
        XCTAssertTrue(events.all.isEmpty)
        XCTAssertEqual(link.phase, .idle)
        XCTAssertFalse(link.handle(Frame(type: .ping, payload: Data())))
    }

    func testDeclineAndBusy() async {
        let (a, ea, b, eb, readers) = pair()
        defer { readers.forEach { $0.cancel() } }
        a.invite(video: true)
        await waitUntil { !eb.all.isEmpty }
        XCTAssertFalse(b.invite(video: true), "one call per session")
        b.answer(accept: false)
        await waitUntil { ea.all.contains(.declined(.declined)) }
        XCTAssertEqual(a.phase, .idle)
    }

    func testRingingTimesOut() async {
        let (a, ea, b, eb, readers) = pair()
        defer { readers.forEach { $0.cancel() } }
        a.invite(video: false)
        await waitUntil { !eb.all.isEmpty }
        b.tick(now: Date().addingTimeInterval(31))
        await waitUntil { ea.all.contains(.declined(.timeout)) }
        XCTAssertEqual(b.phase, .idle)
        XCTAssertTrue(eb.all.contains(.declined(.timeout)))
    }

    func testClosingEndsTheCall() async {
        let (a, ea, b, eb, readers) = pair()
        defer { readers.forEach { $0.cancel() } }
        a.invite(video: true)
        await waitUntil { !eb.all.isEmpty }
        b.answer(accept: true)
        await waitUntil { a.isLive }
        b.close()
        await waitUntil { !a.isLive }
        XCTAssertTrue(ea.all.contains { if case .ended(.sessionEnded, true, _) = $0 { return true } else { return false } })
        XCTAssertFalse(b.invite(video: true))
    }
}

final class CallAudioTests: XCTestCase {
    private func tone(_ frames: Int) -> AVAudioPCMBuffer {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = b.frameCapacity
        for i in 0..<frames { b.floatChannelData![0][i] = sin(Float(i) * 0.05) * 0.3 }
        return b
    }

    func testBothCodecsRoundTrip() throws {
        for codec in [CallAudioCodec.opus, .aacELD] {
            let enc = try XCTUnwrap(CallAudioEncoder(prefer: codec))
            XCTAssertEqual(enc.format.codec, codec)
            // 1 s in uneven pieces, as the microphone delivers it.
            var packets: [Data] = []
            for size in [441, 1024, 4800, 39_735] { packets += enc.encode(tone(size)) }
            XCTAssertGreaterThanOrEqual(packets.count, 40, "\(codec)")
            let wire = try CallAudioFormat(decoding: enc.format.encoded())
            if codec == .opus { XCTAssertTrue(wire.format.cookie.isEmpty) }
            let dec = try XCTUnwrap(CallAudioDecoder(wire))
            let decoded = packets.compactMap(dec.decode).reduce(0) { $0 + Int($1.frameLength) }
            XCTAssertGreaterThan(decoded, 40_000, "\(codec)")
            XCTAssertLessThan(packets.map(\.count).max() ?? 0, 400)
        }
    }

    func testJitterBufferWaitsGrowsAndSkips() {
        var j = JitterBuffer(least: 2, most: 6)
        XCTAssertEqual(j.arrived(held: 1), .hold)
        XCTAssertEqual(j.arrived(held: 2), .play(count: 2))
        for _ in 0..<4 { XCTAssertEqual(j.arrived(held: 1), .play(count: 1)) }
        XCTAssertEqual(j.arrived(held: 1), .drop, "more than 120 ms behind")
        for _ in 0..<6 { j.played() }
        XCTAssertEqual(j.target, 3, "ran dry: a bigger cushion")
        XCTAssertEqual(j.arrived(held: 2), .hold)
    }
}
