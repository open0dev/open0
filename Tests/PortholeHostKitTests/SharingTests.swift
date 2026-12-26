// SPDX-License-Identifier: Apache-2.0

import AppKit
import PortholeCore
import XCTest
@testable import PortholeHostKit

final class SharingTests: XCTestCase {
    private func board() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("porthole-test-\(UUID().uuidString)")) }

    private func content(_ b: NSPasteboard) -> ClipboardContent? {
        if case .content(let c) = MacClipboard.read(b) { return c }
        return nil
    }

    func testTextAndPictures() throws {
        let b = board()
        defer { b.releaseGlobally() }
        MacClipboard.write(.text("héllo"), to: b)
        XCTAssertEqual(content(b), .text("héllo"))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        MacClipboard.write(.png(png), to: b)
        XCTAssertEqual(content(b), .png(png))
        XCTAssertNotNil(b.data(forType: .tiff))
        // Not a picture: what is there stays.
        MacClipboard.write(.png(Data([0x89, 0x50, 0x4E, 0x47, 0])), to: b)
        XCTAssertEqual(content(b), .png(png))
        // Only a TIFF, as from some apps.
        b.clearContents()
        b.setData(rep.tiffRepresentation, forType: .tiff)
        if case .png? = content(b) {} else { XCTFail() }
    }

    func testPasswordsAreNeverSent() {
        for type in MacClipboard.secret {
            let b = board()
            b.clearContents()
            b.setString("hunter2", forType: .string)
            b.setString("", forType: NSPasteboard.PasteboardType(type))
            guard case .unavailable(let why)? = content(b) else { return XCTFail(type) }
            XCTAssertFalse(why.contains("hunter2"))
            b.releaseGlobally()
        }
    }

    func testFilesAndNothing() throws {
        let b = board()
        defer { b.releaseGlobally() }
        b.clearContents()
        if case .unavailable? = content(b) {} else { XCTFail() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: url)
        b.writeObjects([url as NSURL])
        guard case .files(let urls) = MacClipboard.read(b) else { return XCTFail() }
        XCTAssertEqual(urls.map(\.lastPathComponent), [url.lastPathComponent])
        // Too large to send.
        b.clearContents()
        b.setString(String(repeating: "x", count: ClipboardContent.maxText + 1), forType: .string)
        if case .unavailable? = content(b) {} else { XCTFail() }
    }

    func testReceivedFilesAreQuarantined() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: url)
        MacClipboard.quarantine(url)
        XCTAssertNotNil(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
    }

    func testOldStateTurnsNothingOff() throws {
        let s = try JSONDecoder().decode(HostSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(s.shareClipboard && s.shareAudio && s.allowResize)
        let off = try JSONDecoder().decode(HostSettings.self, from: Data(#"{"shareClipboard":false}"#.utf8))
        XCTAssertFalse(off.shareClipboard)
    }

    /// The real screen and sound of this Mac, if this process may capture them. Never its clipboard or display sizes.
    func testWholeSession() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw XCTSkip("no Screen Recording permission") }
        let (a, b) = PipeStream.pair()
        let session = Session(channel: MessageChannel(b), info: SessionInfo(peerName: "Test", via: .tailscale, deviceID: nil),
                              hostID: "h", hostName: "Mac", streamConfig: .init(maxWidth: 800, fps: 30, bitrate: 2_000_000))
        var settings = HostSettings()
        settings.shareClipboard = false
        settings.allowResize = false
        session.permissions = { settings }
        let run = Task { await session.run() }
        let client = MessageChannel(a)
        let ok = try await client.expect(.authOK, as: AuthOK.self, timeout: .seconds(20))
        XCTAssertEqual(ok.acceptsClipboard, true)       // offered, then refused with where to turn it on
        XCTAssertEqual(ok.acceptsFit, false)
        XCTAssertEqual(ok.acceptsAudio, true)
        XCTAssertEqual(ok.acceptsDisplays, true)
        XCTAssertEqual(ok.acceptsPointer, true)
        XCTAssertFalse(ok.displays.isEmpty)
        XCTAssertTrue(ok.displays.contains { $0.id == ok.display })

        client.send(.clipboardRequest)
        client.send(.clipboard, try XCTUnwrap(ClipboardContent.text("must not arrive").encoded()))
        client.send(.fileOffer, json: FileOffer(id: 1, name: "x", size: 1))
        client.send(.audio, json: AudioRequest(on: true))
        client.send(.selectDisplay, json: DisplayRequest(id: ok.display, fitWidth: 800, fitHeight: 600))
        var seen: Set<UInt8> = []
        let wanted: [MessageType] = [.clipboard, .fileAnswer, .videoFormat, .videoFrame, .displays, .audioFormat]
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !wanted.allSatisfy({ seen.contains($0.rawValue) }) {
            let f = try await withTimeout(.seconds(20)) { try await client.nextFrame() }
            seen.insert(f.type.rawValue)
            switch f.type {
            case .clipboard: if case .unavailable = try ClipboardContent(decoding: f.payload) {} else { XCTFail("clipboard was off") }
            case .fileAnswer: XCTAssertFalse(try f.decodeJSON(FileAnswer.self).ok)
            case .displays: XCTAssertFalse(try f.decodeJSON(DisplayList.self).fitted)
            default: break
            }
        }
        for w in wanted { XCTAssertTrue(seen.contains(w.rawValue), "\(w)") }
        client.close()
        await run.value
    }
}
