// SPDX-License-Identifier: Apache-2.0

import Combine
import PortholeCore
import UIKit
import XCTest
@testable import Porthole

/// The whole client, against the demo Mac.
@MainActor
final class DemoTests: XCTestCase {
    private var model: SessionModel!

    override func setUp() async throws {
        model = SessionModel(host: DemoMac.host)
        model.start()
        try await until { self.model.state == .connected }
    }
    override func tearDown() async throws { model.stop() }

    private func until(_ what: String = "", _ test: @escaping () -> Bool) async throws {
        // Generous so a loaded CI machine doesn't flake on the demo's streaming pipeline.
        for _ in 0..<400 { if test() { return }; try await Task.sleep(for: .milliseconds(50)) }
        XCTFail("timed out \(what)")
    }

    func testPictureArrives() async throws {
        try await until("picture") { self.model.renderer.videoSize.width == 1920 }
        XCTAssertNotNil(model.extras.display)
        XCTAssertFalse(model.canChangeQuality)
        XCTAssertFalse(model.canUnlock)
    }

    func testCopyAndPaste() async throws {
        let e = model.extras
        XCTAssertTrue(e.hasClipboard)
        e.got(.text("not asked for"))
        XCTAssertNotEqual(UIPasteboard.general.string, "not asked for", "the Mac can't set the clipboard by itself")
        e.copyFromMac()
        XCTAssertTrue(e.fetching)
        try await until("copy") { !e.fetching }
        XCTAssertNotNil(UIPasteboard.general.string)
        e.paste(.text("from the phone"))
        try await Task.sleep(for: .milliseconds(300))
        e.copyFromMac()
        try await until("copy again") { UIPasteboard.general.string == "from the phone" }
        e.paste(.text(String(repeating: "x", count: ClipboardContent.maxText + 1)))
        XCTAssertNotNil(e.notice)
    }

    func testDisplaysAndFit() async throws {
        let e = model.extras
        XCTAssertEqual(e.displays.count, 2)
        e.choose(2)
        try await until("display") { e.display == 2 }
        e.area = CGSize(width: 400, height: 800)
        e.setFitted(true)
        try await until("fit") { e.fitted && self.model.renderer.videoSize.height > self.model.renderer.videoSize.width * 0.9 }
        e.setFitted(false)
        try await until("unfit") { !e.fitted }
    }

    func testFilesAreRefusedPolitely() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("a.txt")
        try Data("hi".utf8).write(to: url)
        // A notice shows for only 4 seconds: keep every one rather than poll for it.
        let seen = Notices()
        let watch = model.extras.$notice.sink { if let n = $0 { seen.add(n) } }
        defer { watch.cancel() }
        try await until("files") { self.model.extras.hasClipboard }
        model.extras.send([url])
        try await until("refusal") { seen.contains("a.txt") }
        XCTAssertNil(model.extras.progress)
    }

    func testSoundStartsAndStops() async throws {
        let e = model.extras
        e.setSound(true)
        XCTAssertTrue(e.soundOn)
        try await Task.sleep(for: .seconds(1))
        e.setSound(false)
        XCTAssertFalse(e.soundOn)
    }

    func testEverythingResetsAtTheEnd() async throws {
        model.extras.setSound(true)
        model.stop()
        let e = model.extras
        XCTAssertFalse(e.hasClipboard || e.hasAudio || e.canFit || e.soundOn || e.fetching)
        XCTAssertTrue(e.displays.isEmpty)
        model.start()
        try await until("again") { self.model.state == .connected && e.hasClipboard }
    }

    /// However the session ends (here: the reader saw the connection drop), its call ends too.
    func testTheCallEndsWithTheSession() async throws {
        let call = try XCTUnwrap(model.call, "the demo Mac takes calls")
        model.state = .ended(String(localized: "Disconnected"))
        XCTAssertNil(model.call)
        XCTAssertEqual(call.phase, .idle)
        XCTAssertFalse(call.link.isLive)
    }

    func testTerminal() async throws {
        let t = SessionModel(host: DemoMac.host, kind: .terminal)
        var text = ""
        t.onTerminal = { if case .output(let d) = $0 { text += String(decoding: d, as: UTF8.self) } }
        t.start()
        try await until("prompt") { text.contains("demo@mac") }
        t.type(Data("whoami\r".utf8))
        try await until("answer") { text.contains("demo\r\n") }
        t.type(Data("exit\r".utf8))
        try await until("end") { if case .ended = t.state { return true }; return false }
        t.stop()
    }
}

private final class Notices: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ n: String) { lock.withLock { all.append(n) } }
    func contains(_ text: String) -> Bool { lock.withLock { all.contains { $0.contains(text) } } }
}
