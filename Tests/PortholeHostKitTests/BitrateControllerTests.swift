// SPDX-License-Identifier: Apache-2.0

import VideoToolbox
import XCTest
@testable import PortholeHostKit

final class BitrateControllerTests: XCTestCase {
    func testCutsFastWhenBehindAndStopsAtTheFloor() {
        var c = BitrateController(ceiling: 20_000_000)
        XCTAssertEqual(c.second(encoded: 30, skipped: 30), 14_000_000)
        XCTAssertEqual(c.second(encoded: 30, skipped: 30), 9_800_000)
        for _ in 0..<20 { _ = c.second(encoded: 10, skipped: 50) }
        XCTAssertEqual(c.current, 2_500_000)                // ceiling / 8
        XCTAssertNil(c.second(encoded: 10, skipped: 50))
    }

    func testClimbsBackSlowlyAndNeverPastTheCeiling() {
        var c = BitrateController(ceiling: 10_000_000)
        _ = c.second(encoded: 10, skipped: 50)              // 7 Mbps
        XCTAssertNil(c.second(encoded: 60, skipped: 0))
        XCTAssertNil(c.second(encoded: 60, skipped: 0))
        XCTAssertEqual(c.second(encoded: 60, skipped: 0), 8_050_000)
        for _ in 0..<30 { _ = c.second(encoded: 60, skipped: 0) }
        XCTAssertEqual(c.current, 10_000_000)
    }

    func testAFewSkipsHoldAndAStillScreenSaysNothing() {
        var c = BitrateController(ceiling: 10_000_000)
        _ = c.second(encoded: 10, skipped: 50)
        let held = c.current
        for _ in 0..<10 { XCTAssertNil(c.second(encoded: 55, skipped: 5)) }    // under 20%: hold, no climb
        for _ in 0..<10 { XCTAssertNil(c.second(encoded: 1, skipped: 3)) }     // too few frames to judge
        XCTAssertEqual(c.current, held)
    }

    func testALowCeilingIsItsOwnFloor() {
        var c = BitrateController(ceiling: 400_000)
        XCTAssertNil(c.second(encoded: 0, skipped: 60))
        XCTAssertEqual(c.current, 400_000)
    }

    func testACallLowersTheCeilingAndSaysWhenCutting() {
        var c = BitrateController(ceiling: 10_000_000)
        XCTAssertEqual(c.setCallBudget(800_000), 9_200_000)
        for _ in 0..<30 { _ = c.second(encoded: 60, skipped: 0) }
        XCTAssertEqual(c.current, 9_200_000, "never climbs into the camera's share")
        XCTAssertFalse(c.cutting)
        _ = c.second(encoded: 10, skipped: 50)
        XCTAssertTrue(c.cutting)
        XCTAssertNil(c.setCallBudget(0))
        for _ in 0..<30 { _ = c.second(encoded: 60, skipped: 0) }
        XCTAssertEqual(c.current, 10_000_000)
    }

    /// During a call the encoder also gets a quarter-second cap, so a keyframe stays small (docs/PROTOCOL.md, Fragments).
    func testACallCapsKeyframes() {
        XCTAssertEqual(ScreenStreamer.rateLimits(bitrate: 8_000_000, keyframeCap: nil).count, 2)
        let capped = ScreenStreamer.rateLimits(bitrate: 8_000_000, keyframeCap: ScreenStreamer.callKeyframeCap)
        XCTAssertEqual(capped.map(\.doubleValue), [1_500_000, 1, 375_000, 0.25], "a fast link's average isn't lowered")
        let slow = ScreenStreamer.rateLimits(bitrate: 1_000_000, keyframeCap: ScreenStreamer.callKeyframeCap)
        XCTAssertEqual(slow.map(\.doubleValue), [187_500, 1, Double(ScreenStreamer.callKeyframeCap), 0.25])
        for b in [500_000, 2_000_000, 20_000_000] {
            let l = ScreenStreamer.rateLimits(bitrate: b, keyframeCap: ScreenStreamer.callKeyframeCap).map(\.doubleValue)
            XCTAssertGreaterThanOrEqual(l[2] / l[3], Double(b) / 8, "the quarter-second cap never goes under the average")
        }
    }

    /// The encoders take both pairs (the one-second cap and the call's quarter second).
    func testTheEncoderTakesTwoLimits() throws {
        for codec in [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC] {
            var session: VTCompressionSession?
            let st = VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: codec,
                                                encoderSpecification: nil, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session)
            guard st == noErr, let session else { continue }
            let limits = ScreenStreamer.rateLimits(bitrate: 2_000_000, keyframeCap: ScreenStreamer.callKeyframeCap)
            XCTAssertEqual(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray), noErr)
            VTCompressionSessionInvalidate(session)
        }
    }
}
