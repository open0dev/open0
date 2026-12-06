// SPDX-License-Identifier: Apache-2.0
import XCTest
import AppKit
@testable import PortholeHostKit

final class TextFocusTests: XCTestCase {
    private func typing(_ role: String?, web: Bool = false, inside: Bool = false, new: Bool = false) -> Bool? {
        TextFocus.typing(.init(role: role, editableWeb: web, containsClick: inside, isNew: new))
    }

    func testDecisions() {
        XCTAssertEqual(typing("AXTextField", inside: true), true)
        XCTAssertEqual(typing("AXTextArea", new: true), true)          // a search button that opens a field
        XCTAssertEqual(typing("AXWebArea", web: true, inside: true), true)
        XCTAssertNil(typing("AXTextField"))                            // a button, while the field keeps the focus
        XCTAssertEqual(typing("AXButton", inside: true), false)
        XCTAssertEqual(typing(nil), false)
    }

    func testIBeamPointer() {
        _ = NSApplication.shared                                       // pointer images need an app
        let beam = NSCursor.iBeam
        XCTAssertTrue(TextFocus.isIBeam(hotSpot: beam.hotSpot, size: beam.image.size))
        let s = beam.image.size, h = beam.hotSpot                     // the enlarged pointer
        XCTAssertTrue(TextFocus.isIBeam(hotSpot: CGPoint(x: h.x * 2, y: h.y * 2), size: CGSize(width: s.width * 2, height: s.height * 2)))
        for other in [NSCursor.arrow, .pointingHand, .openHand] {
            XCTAssertFalse(TextFocus.isIBeam(hotSpot: other.hotSpot, size: other.image.size))
        }
    }
}
