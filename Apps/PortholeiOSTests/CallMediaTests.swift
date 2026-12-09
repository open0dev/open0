// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import XCTest
@testable import Porthole

/// The camera runs only inside a call: turning it on after the call ended (a permission prompt answered late) does
/// nothing, and a new voice call never keeps a capture from before.
final class CallMediaTests: XCTestCase {
    func testTheCameraStaysOffOutsideACall() {
        let (stream, _) = PipeStream.pair()
        let media = CallMedia(link: CallLink(channel: MessageChannel(stream), peerAccepts: true))
        media.setCamera(true)
        XCTAssertEqual(media.cameraStartCount, 0, "before any call")
        media.start(sendVideo: false)
        media.setCamera(true)
        XCTAssertEqual(media.cameraStartCount, 1, "a voice call can turn the camera on")
        media.stop()
        media.setCamera(true)
        XCTAssertEqual(media.cameraStartCount, 1, "after the end, nothing starts")
        media.start(sendVideo: false)
        XCTAssertEqual(media.cameraStartCount, 1, "a new voice call doesn't start the camera")
        media.stop()
    }

    /// The link's media handler doesn't keep the media (and its renderer) alive.
    func testTheLinkDoesntKeepTheCallsMedia() async {
        let (stream, _) = PipeStream.pair()
        let link = CallLink(channel: MessageChannel(stream), peerAccepts: true)
        weak var media: CallMedia?
        await MainActor.run {
            var model: CallModel? = CallModel(link: link, peerName: "Sample Mac")
            media = model?.media
            model = nil
            _ = model
        }
        XCTAssertNil(media)
    }
}
