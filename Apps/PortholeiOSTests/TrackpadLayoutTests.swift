// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import Porthole

final class TrackpadLayoutTests: XCTestCase {
    func testFitsEveryScreen() {
        for size in [CGSize(width: 375, height: 667), CGSize(width: 667, height: 375), CGSize(width: 440, height: 956),
                     CGSize(width: 669, height: 951), CGSize(width: 1376, height: 1032)] {
            let panel = TrackpadLayout.panel(in: size, bottomInset: 34)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(panel), "\(size)")
            let pad = TrackpadLayout.pad(panel)
            XCTAssertGreaterThan(pad.height, 100)
            XCTAssertLessThanOrEqual(pad.maxY + TrackpadLayout.buttons, panel.maxY + 0.01)
            XCTAssertGreaterThanOrEqual(pad.minY, panel.minY + TrackpadLayout.handle)
        }
    }

    private let space = CGRect(x: 12, y: 111, width: 416, height: 799)

    private func assertEqual(_ a: CGRect, _ b: CGRect, line: UInt = #line) {
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] {
            XCTAssertEqual(x, y, accuracy: 0.01, line: line)
        }
    }

    func testMovingStaysOnScreen() {
        let panel = CGRect(x: 100, y: 500, width: 200, height: 200)
        assertEqual(TrackpadLayout.moved(panel, by: CGSize(width: 10, height: -20), in: space), panel.offsetBy(dx: 10, dy: -20))
        for t in [CGSize(width: -900, height: -900), CGSize(width: 900, height: 900)] {
            let m = TrackpadLayout.moved(panel, by: t, in: space)
            XCTAssertTrue(space.contains(m))
            XCTAssertEqual(m.size, panel.size)
        }
    }

    func testResizingKeepsTheOppositeCornerAndItsLimits() {
        let panel = CGRect(x: 100, y: 500, width: 220, height: 220)
        let left = TrackpadLayout.resized(panel, by: CGSize(width: -30, height: -40), leftCorner: true, in: space)
        assertEqual(left, CGRect(x: 70, y: 460, width: 250, height: 260))
        let right = TrackpadLayout.resized(panel, by: CGSize(width: 30, height: 10), leftCorner: false, in: space)
        assertEqual(right, CGRect(x: 100, y: 510, width: 250, height: 210))
        for corner in [true, false] {
            for d in [CGFloat(-2000), 2000] {
                let r = TrackpadLayout.resized(panel, by: CGSize(width: d, height: d), leftCorner: corner, in: space)
                XCTAssertTrue(space.insetBy(dx: -0.01, dy: -0.01).contains(r))
                XCTAssertGreaterThanOrEqual(r.width, TrackpadLayout.smallest.width - 0.01)
                XCTAssertGreaterThanOrEqual(r.height, TrackpadLayout.smallest.height - 0.01)
            }
        }
    }

    func testPlacementIsRememberedAndFitsAnotherScreen() throws {
        let panel = CGRect(x: 150, y: 300, width: 240, height: 210)
        let p = try XCTUnwrap(TrackpadLayout.Placement(stored: TrackpadLayout.Placement(panel, in: space).stored))
        assertEqual(p.panel(in: space), panel)
        let small = CGRect(x: 12, y: 60, width: 200, height: 180)
        XCTAssertTrue(small.insetBy(dx: -0.01, dy: -0.01).contains(p.panel(in: small)))
        // A corner stays that corner.
        let corner = TrackpadLayout.moved(panel, by: CGSize(width: 900, height: 900), in: space)
        let again = TrackpadLayout.Placement(corner, in: space).panel(in: small)
        XCTAssertEqual(again.maxX, small.maxX, accuracy: 0.01)
        XCTAssertEqual(again.maxY, small.maxY, accuracy: 0.01)
        for bad in ["", "1,2", "a,b,c,d", "2,0,200,200", "nan,0,200,200", "-1,0,200,200"] {
            XCTAssertNil(TrackpadLayout.Placement(stored: bad), bad)
        }
    }

    func testPictureTakesTheLargerSide() throws {
        let size = CGSize(width: 440, height: 956)
        func space(_ y: CGFloat, _ h: CGFloat) -> CGRect? {
            TrackpadLayout.pictureSpace(beside: CGRect(x: 12, y: y, width: 416, height: h), in: size, top: 107, bottom: 34)
        }
        XCTAssertEqual(try XCTUnwrap(space(600, 300)).maxY, 592)
        XCTAssertEqual(try XCTUnwrap(space(111, 300)).minY, 419)
        XCTAssertNil(space(300, 400), "floats when neither side has room")
        XCTAssertNil(TrackpadLayout.pictureSpace(beside: CGRect(x: 500, y: 150, width: 300, height: 200),
                                                 in: CGSize(width: 956, height: 440), top: 48, bottom: 21))
    }

    func testPointerIsDrawnHereOnlyWhenThePictureIsLate() {
        XCTAssertFalse(PointerEcho.wanted(lag: nil, before: true))
        XCTAssertFalse(PointerEcho.wanted(lag: 20, before: true))
        XCTAssertFalse(PointerEcho.wanted(lag: 45, before: false))
        XCTAssertTrue(PointerEcho.wanted(lag: 45, before: true))
        XCTAssertTrue(PointerEcho.wanted(lag: 200, before: false))
        XCTAssertEqual(PointerEcho.linger(lag: 500), 1.3, accuracy: 0.001)
        XCTAssertEqual(PointerEcho.linger(lag: 60_000), 3)
    }
}
