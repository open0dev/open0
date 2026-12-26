// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import XCTest
@testable import PortholeCore

final class LaunchFeatureTests: XCTestCase {
    // MARK: Clipboard

    func testClipboardRoundTrip() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2])
        for c in [ClipboardContent.text("héllo 👋"), .png(png), .unavailable("no"), .text("")] {
            XCTAssertEqual(try ClipboardContent(decoding: XCTUnwrap(c.encoded())), c)
        }
        XCTAssertNil(ClipboardContent.text(String(repeating: "a", count: ClipboardContent.maxText + 1)).encoded())
        XCTAssertThrowsError(try ClipboardContent(decoding: Data()))
        XCTAssertThrowsError(try ClipboardContent(decoding: Data([1, 0xFF, 0xFE])))
        XCTAssertThrowsError(try ClipboardContent(decoding: Data([2, 1, 2, 3, 4])))
        XCTAssertThrowsError(try ClipboardContent(decoding: Data([9])))
    }

    // MARK: Files

    func testSafeNames() {
        XCTAssertEqual(FileName.safe("a.txt"), "a.txt")
        XCTAssertEqual(FileName.safe("../../etc/passwd"), "_.._etc_passwd")
        XCTAssertEqual(FileName.safe("/abs"), "_abs")
        XCTAssertEqual(FileName.safe(".zshrc"), "zshrc")
        XCTAssertEqual(FileName.safe("a\u{0}b\nc"), "a_b_c")
        XCTAssertEqual(FileName.safe("a\u{202E}gpj.exe"), "a_gpj.exe")
        for s in ["", ".", "..", "   "] { XCTAssertEqual(FileName.safe(s), "File") }
        let long = FileName.safe(String(repeating: "é", count: 300) + ".pdf")
        XCTAssertLessThanOrEqual(long.utf8.count, 200)
        XCTAssertTrue(long.hasSuffix(".pdf"))
        XCTAssertEqual(FileName.numbered("R.pdf", 2), "R 2.pdf")
        XCTAssertEqual(FileName.numbered("R", 3), "R 3")
        XCTAssertEqual(FileName.numbered("R", 1), "R")
    }

    /// Two ends joined by a queue, as a session joins them.
    private final class Pair: @unchecked Sendable {
        var a: FileTransfers!, b: FileTransfers!
        let q = DispatchQueue(label: "pair")
        let lock = NSLock()
        var events: [FileTransfers.Event] = []
        var inFlight: Int64 = 0, most: Int64 = 0
        var drop: (MessageType) -> Bool = { _ in false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        init() {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            a = FileTransfers { [weak self] t, d in
                guard let self else { return false }
                if t == .fileData { self.lock.withLock { self.inFlight += Int64(d.count - 4); self.most = max(self.most, self.inFlight) } }
                self.q.async { if !self.drop(t) { self.b.handle(Frame(type: t, payload: d)) } }
                return true
            }
            b = FileTransfers { [weak self] t, d in
                guard let self else { return false }
                self.q.async {
                    if t == .fileAck { self.lock.withLock { self.inFlight = 0 } }
                    self.a.handle(Frame(type: t, payload: d))
                }
                return true
            }
            b.destination = { [folder] _ in folder.appendingPathComponent("in") }
            b.onEvent = { [weak self] e in guard let self else { return }; if case .progress = e {} else { self.lock.withLock { self.events.append(e) } } }
        }
        func file(_ name: String, _ data: Data) -> URL {
            let u = folder.appendingPathComponent(name)
            try? data.write(to: u)
            return u
        }
        func wait(_ n: Int) -> [FileTransfers.Event] {
            for _ in 0..<500 { if lock.withLock({ events.count >= n }) { break }; usleep(10_000) }
            return lock.withLock { events }
        }
        var inbox: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("in").path)) ?? []).sorted() }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    func testFilesArriveWholeAndNeverReplace() throws {
        let p = Pair()
        let big = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let one = p.file("one.bin", big), empty = p.file("empty.txt", Data())
        p.a.send([one, empty, one])
        XCTAssertEqual(p.wait(3).count, 3)
        XCTAssertEqual(p.inbox, ["empty.txt", "one 2.bin", "one.bin"])
        for n in ["one.bin", "one 2.bin"] {
            XCTAssertEqual(try Data(contentsOf: p.folder.appendingPathComponent("in/\(n)")), big)
        }
        XCTAssertLessThanOrEqual(p.most, FileTransfers.window + Int64(FileTransfers.chunk))
    }

    func testRefusalAndFolders() {
        let p = Pair()
        let box = NSMutableArray()
        p.a.onEvent = { e in if case .failed(let n, let why) = e { p.lock.withLock { box.add("\(n): \(why)") } } }
        p.b.destination = { _ in throw WireError.unexpected("Locked.") }
        p.a.send([p.file("x", Data([1])), p.folder])
        for _ in 0..<300 { if p.lock.withLock({ box.count >= 2 }) { break }; usleep(10_000) }
        XCTAssertEqual(box.firstObject as? String, "x: Locked.")
        XCTAssertTrue((box.lastObject as? String ?? "").contains("Folders"))
        XCTAssertEqual(p.inbox, [])
    }

    func testEndedSessionLeavesNothing() {
        let p = Pair()
        p.drop = { $0 == .fileData }            // never finishes
        p.a.send([p.file("x", Data(count: 500_000))])
        for _ in 0..<300 { if !p.inbox.isEmpty { break }; usleep(10_000) }
        XCTAssertEqual(p.inbox.count, 1, "a hidden partial file")
        p.b.close()
        XCTAssertEqual(p.inbox, [])
    }

    func testLyingSenderIsStopped() {
        let p = Pair()
        func json<T: Encodable>(_ v: T) -> Data { try! JSONEncoder().encode(v) }
        p.b.handle(Frame(type: .fileOffer, payload: json(FileOffer(id: 7, name: "x", size: 3))))
        p.b.handle(Frame(type: .fileData, payload: Data([0, 0, 0, 7, 1, 2, 3, 4])))
        guard case .failed(_, let why)? = p.wait(1).first else { return XCTFail() }
        XCTAssertTrue(why.contains("larger"))
        XCTAssertEqual(p.inbox, [])
        p.b.handle(Frame(type: .fileOffer, payload: json(FileOffer(id: 8, name: "x", size: -1))))
        p.b.handle(Frame(type: .fileOffer, payload: json(FileOffer(id: 9, name: "x", size: .max))))
        p.b.handle(Frame(type: .fileData, payload: Data([0, 0, 0, 9, 1])))
        p.b.settle()
        XCTAssertEqual(p.inbox, [])
    }

    // MARK: Displays

    func testFloodIsBoundedAndSharingCanEnd() throws {
        func json<T: Encodable>(_ v: T) -> Data { try! JSONEncoder().encode(v) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lock = NSLock()
        var answers: [FileAnswer] = [], on = true
        let t = FileTransfers { type, d in
            if type == .fileAnswer, let a = try? JSONDecoder().decode(FileAnswer.self, from: d) { lock.withLock { answers.append(a) } }
            return true
        }
        t.destination = { _ in folder }
        t.allowed = { lock.withLock { on } }
        let offer = { (id: UInt32) in t.handle(Frame(type: .fileOffer, payload: json(FileOffer(id: id, name: "a", size: 1 << 30)))); t.settle() }
        offer(1)
        // One oversized piece ends the file, and never blocks the reader.
        t.handle(Frame(type: .fileData, payload: Data([0, 0, 0, 1]) + Data(count: 1 << 20)))
        t.settle()
        XCTAssertEqual(lock.withLock { answers.last?.ok }, false)
        offer(2)
        XCTAssertEqual(lock.withLock { answers.last?.ok }, true)
        for _ in 0..<5000 { t.handle(Frame(type: .fileData, payload: Data([0, 0, 0, 9]) + Data(count: FileTransfers.chunk))) }
        t.settle()
        t.cancel()
        offer(3)
        lock.withLock { on = false }            // locked, or switched off
        t.handle(Frame(type: .fileData, payload: Data([0, 0, 0, 3]) + Data(count: 10)))
        t.settle()
        XCTAssertEqual(lock.withLock { answers.last }, FileAnswer(id: 3, ok: false, fromSender: false, reason: "Sharing ended."))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testCancelEndsTheWholeBatch() throws {
        let urls = try (0..<3).map { i -> URL in
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(i)")
            try Data([1]).write(to: u)
            return u
        }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let lock = NSLock()
        var offers: [FileOffer] = []
        let t = FileTransfers { type, d in
            if type == .fileOffer, let o = try? JSONDecoder().decode(FileOffer.self, from: d) { lock.withLock { offers.append(o) } }
            return true
        }
        t.send(urls)
        t.settle()
        let first = try XCTUnwrap(lock.withLock { offers.first })
        t.handle(Frame(type: .fileAnswer, payload: try JSONEncoder().encode(FileAnswer(id: first.id, ok: false, fromSender: false, reason: "Cancelled."))))
        t.settle()
        XCTAssertEqual(lock.withLock { offers.count }, 1)
    }

    func testFitPicksShapeAndReadableSize() {
        let modes = [(2560, 1600), (1920, 1200), (1728, 1117), (1512, 982), (1280, 800), (1024, 768), (1600, 900), (800, 600)]
            .map { DisplayFit.Mode(width: $0.0, height: $0.1, pixelWidth: $0.0 * 2) }
        func pick(_ w: Double, _ h: Double) -> DisplayFit.Mode? { DisplayFit.best(modes, width: w, height: h).map { modes[$0] } }
        XCTAssertEqual(pick(1024, 768)?.width, 1024)                // iPad
        XCTAssertEqual(pick(874, 402)?.width, 1600)                 // phone on its side: the widest shape
        XCTAssertGreaterThanOrEqual(pick(390, 600)?.width ?? 0, 1024)
        XCTAssertNil(pick(0, 0))
        XCTAssertNil(pick(.infinity, 100))
        XCTAssertNil(DisplayFit.best([], width: 800, height: 600))
    }

    // MARK: Sound

    func testSoundSurvivesTheTrip() throws {
        let pcm = try XCTUnwrap(AudioFormat.pcm(48_000, 2))
        let enc = try XCTUnwrap(AudioEncoder(input: pcm))
        let f = try AudioFormat(decoding: enc.format.encoded())
        XCTAssertEqual(f, enc.format)
        let dec = try XCTUnwrap(AudioDecoder(f))
        var frames = 0, bytes = 0, peak: Float = 0, t = 0
        for _ in 0..<50 {
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960))
            b.frameLength = 960
            for i in 0..<960 {
                let v = 0.5 * sin(2 * Float.pi * 440 * Float(t) / 48_000)
                b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
                t += 1
            }
            for p in enc.encode(b) {
                bytes += p.count
                guard let out = dec.decode(p) else { continue }
                frames += Int(out.frameLength)
                for i in 0..<Int(out.frameLength) { peak = max(peak, abs(out.floatChannelData![0][i])) }
            }
        }
        XCTAssertGreaterThan(frames, 44_000)
        XCTAssertEqual(peak, 0.5, accuracy: 0.1)
        XCTAssertLessThan(bytes, 30_000, "about 128 kbps")
        XCTAssertNil(dec.decode(Data()))
        XCTAssertThrowsError(try AudioFormat(decoding: Data([0, 0, 0, 0, 9, 0, 0])))
    }

    // MARK: Old versions

    func testOldMacsOfferNothingNew() throws {
        let old = #"{"hostID":"h","hostName":"Studio","via":"tailcat","displays":[]}"#
        let ok = try JSONDecoder().decode(AuthOK.self, from: Data(old.utf8))
        XCTAssertNil(ok.acceptsClipboard)
        XCTAssertNil(ok.acceptsAudio)
        XCTAssertNil(ok.acceptsDisplays)
        XCTAssertNil(ok.acceptsFit)
        XCTAssertNil(ok.acceptsPointer)
        XCTAssertNil(ok.display)
    }

    func testOldPeersSkipNewMessages() throws {
        var d = FrameDecoder()
        d.append(Data([0, 0, 0, 2, 200, 1]) + Wire.encode(.ping))
        XCTAssertEqual(try d.next()?.type, .ping)
    }
}
