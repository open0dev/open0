// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import Porthole

final class SwipeCodeTests: XCTestCase {
    func testDirections() {
        XCTAssertEqual(SwipeCode.direction(of: CGPoint(x: 0, y: -80)), .up)
        XCTAssertEqual(SwipeCode.direction(of: CGPoint(x: 10, y: 90)), .down)
        XCTAssertEqual(SwipeCode.direction(of: CGPoint(x: -70, y: 5)), .left)
        XCTAssertEqual(SwipeCode.direction(of: CGPoint(x: 120, y: -30)), .right)
        XCTAssertNil(SwipeCode.direction(of: CGPoint(x: 10, y: 20)), "too short")
        XCTAssertNil(SwipeCode.direction(of: CGPoint(x: 60, y: 60)), "too diagonal to tell")
    }

    func testTheCode() {
        var code = SwipeCode()
        let seq = SwipeCode.sequence
        for (i, d) in seq.enumerated() {
            XCTAssertEqual(code.add(d, at: Double(i)), i == seq.count - 1)
        }
        // A wrong swipe in the middle starts over; the right ones after it still count.
        var again = SwipeCode()
        for (i, d) in [SwipeCode.Direction.up, .up, .left].enumerated() { XCTAssertFalse(again.add(d, at: Double(i))) }
        var done = false
        for (i, d) in seq.enumerated() { done = again.add(d, at: Double(10 + i)) }
        XCTAssertTrue(done)
        // An extra up before the code is forgiven.
        var extra = SwipeCode()
        XCTAssertFalse(extra.add(.up, at: 0))
        done = false
        for (i, d) in seq.enumerated() { done = extra.add(d, at: Double(1 + i)) }
        XCTAssertTrue(done)
    }

    func testTooSlow() {
        var code = SwipeCode()
        var done = false
        for (i, d) in SwipeCode.sequence.enumerated() { done = code.add(d, at: Double(i) * 2) }
        XCTAssertFalse(done, "ten seconds is longer than the window")
    }

    func testOnByDefault() {
        UserDefaults.standard.removeObject(forKey: Surprises.key)
        XCTAssertTrue(Surprises.enabled)
    }
}
