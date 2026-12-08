// SPDX-License-Identifier: Apache-2.0
import PortholeCore
import UIKit
import XCTest
@testable import Porthole

@MainActor
final class AccessibilityTests: XCTestCase {
    /// Switch Control and Voice Control find these by name ("Tap Right Click"), so the names and their order matter.
    func testSurfaceActions() {
        let view = InputSurfaceView(renderer: VideoRenderer())
        var sent: [InputEvent] = []
        view.onEvent = { sent.append($0) }
        var closed = false
        view.sessionActions = [
            UIAccessibilityCustomAction(name: "Keyboard") { _ in true },
            UIAccessibilityCustomAction(name: "Trackpad") { _ in true },
            UIAccessibilityCustomAction(name: "Close Session") { _ in closed = true; return true },
        ]
        let actions = view.accessibilityCustomActions ?? []
        XCTAssertEqual(actions.map(\.name), ["Click", "Right Click", "Double Click", "Scroll Up", "Scroll Down",
                                             "Keyboard", "Trackpad", "Close Session"])
        XCTAssertTrue(view.isAccessibilityElement)

        // Scroll Up sends a whole scroll: began, a step, ended.
        XCTAssertTrue(actions[3].actionHandler?(actions[3]) ?? false)
        XCTAssertEqual(sent.count, 3)
        XCTAssertTrue(actions[7].actionHandler?(actions[7]) ?? false)
        XCTAssertTrue(closed)
    }
}
