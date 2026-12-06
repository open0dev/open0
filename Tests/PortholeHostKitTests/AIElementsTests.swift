// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import XCTest
@testable import PortholeHostKit

final class AIElementsTests: XCTestCase {
    private let window = CGRect(x: 0, y: 0, width: 800, height: 600)

    private func node(_ role: String, _ title: String? = nil, value: String? = nil, subrole: String? = nil,
                      frame: CGRect = CGRect(x: 10, y: 10, width: 80, height: 20)) -> AINode {
        AINode(role: role, subrole: subrole, title: title, value: value, frame: frame)
    }

    func testPasswordFieldsNeverShowTheirValue() {
        let secure = node("AXTextField", "Password", value: "hunter2", subrole: "AXSecureTextField")
        XCTAssertTrue(secure.secure)
        XCTAssertNil(secure.shownValue)
        XCTAssertEqual(secure.kind, "password field")
        let line = AIElements.line(id: 3, secure, center: CGPoint(x: 50, y: 20), size: CGSize(width: 80, height: 20))
        XCTAssertFalse(line.contains("hunter2"))
        XCTAssertEqual(line, "#3 password field \u{201C}Password\u{201D} at 50,20 80×20")
        // A query must not find a password by its value either.
        XCTAssertFalse(AIElements.matches(secure, "hunter"))
    }

    func testLabelsAndValues() {
        XCTAssertEqual(node("AXButton", "  Send ").label, "Send")
        XCTAssertEqual(AINode(role: "AXTextField", placeholder: "Search").label, "Search")
        XCTAssertEqual(node("AXStaticText", value: "Hello").label, "Hello")
        XCTAssertNil(node("AXStaticText", value: "Hello").shownValue, "text is its label, not a value as well")
        XCTAssertEqual(node("AXTextField", "To", value: "a@b.c").shownValue, "a@b.c")
        var off = node("AXButton", "Send")
        off.enabled = false
        off.focused = true
        XCTAssertEqual(AIElements.line(id: 1, off, center: CGPoint(x: 1.4, y: 2.6), size: CGSize(width: 3, height: 4)),
                       "#1 button \u{201C}Send\u{201D} focused disabled at 1,3 3×4")
    }

    func testLongValuesAreCut() {
        let long = String(repeating: "x", count: 500)
        let line = AIElements.line(id: 1, node("AXTextArea", value: long), center: .zero, size: .zero)
        XCTAssertTrue(line.contains("(500 characters)"))
        XCTAssertLessThan(line.count, 260)
    }

    func testPruning() {
        XCTAssertTrue(AIElements.keep(node("AXButton", "OK"), clip: window, parentLabel: nil))
        XCTAssertTrue(AIElements.keep(node("AXButton"), clip: window, parentLabel: nil), "an unlabeled button can still be pressed")
        XCTAssertFalse(AIElements.keep(node("AXGroup", "Toolbar"), clip: window, parentLabel: nil), "containers are walked, not listed")
        var hidden = node("AXButton", "OK")
        hidden.hidden = true
        XCTAssertFalse(AIElements.keep(hidden, clip: window, parentLabel: nil))
        XCTAssertFalse(AIElements.keep(node("AXButton", "OK", frame: .zero), clip: window, parentLabel: nil))
        XCTAssertFalse(AIElements.keep(node("AXButton", "OK", frame: CGRect(x: 900, y: 10, width: 20, height: 20)),
                                       clip: window, parentLabel: nil), "scrolled out of the window")
        XCTAssertFalse(AIElements.keep(node("AXStaticText", value: "Send"), clip: window, parentLabel: "Send"),
                       "text repeating its button's label")
        XCTAssertTrue(AIElements.keep(node("AXStaticText", value: "Inbox"), clip: window, parentLabel: "Send"))
        XCTAssertFalse(AIElements.keep(node("AXStaticText", value: "  "), clip: window, parentLabel: nil))
        XCTAssertFalse(AIElements.keep(node("AXImage"), clip: window, parentLabel: nil), "decorative images")
        XCTAssertTrue(AIElements.keep(node("AXImage", "Profile photo"), clip: window, parentLabel: nil))
    }

    func testQueryAndActions() {
        XCTAssertTrue(AIElements.matches(node("AXButton", "Send Later"), "send"))
        XCTAssertTrue(AIElements.matches(node("AXTextField", "To", value: "pat@example.com"), "example"))
        XCTAssertTrue(AIElements.matches(node("AXCheckBox", "Bold"), "checkbox"))
        XCTAssertFalse(AIElements.matches(node("AXButton", "Cancel"), "send"))
        XCTAssertEqual(AIElements.axAction(nil).first, "AXPress")
        XCTAssertEqual(AIElements.axAction("show_menu"), ["AXShowMenu"])
        XCTAssertEqual(AIElements.axAction("explode"), [])
    }

    func testPixelsAndPointsRoundTrip() {
        let shot = AIShot(display: 1, bounds: CGRect(x: -1512, y: 0, width: 1512, height: 982), width: 1280, height: 831)
        let r = CGRect(x: -1000, y: 100, width: 200, height: 50)
        let back = shot.points(shot.pixels(r))
        XCTAssertEqual(back.minX, r.minX, accuracy: 0.001)
        XCTAssertEqual(back.width, r.width, accuracy: 0.001)
        // pixel() undoes point().
        let p = shot.point(x: 640, y: 400)!
        XCTAssertEqual(shot.pixel(p).x, 640, accuracy: 0.001)
        XCTAssertEqual(shot.pixel(p).y, 400, accuracy: 0.001)
    }

    func testChangedRegion() {
        let shot = AIShot(display: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 60), width: 100, height: 60)
        let blank = AIFrame(shot: shot, width: 100, height: 60, pixels: [UInt8](repeating: 200, count: 100 * 60 * 4))
        XCTAssertNil(blank.changed(since: blank))

        var noisy = blank
        noisy.pixels[(10 * 100 + 10) * 4] = 210   // below the threshold
        XCTAssertNil(noisy.changed(since: blank))

        var one = blank
        one.pixels[(40 * 100 + 70) * 4 + 1] = 0
        XCTAssertEqual(one.changed(since: blank), CGRect(x: 64, y: 32, width: 16, height: 16))

        one.pixels[(5 * 100 + 99) * 4] = 0       // the last, narrower tile column
        XCTAssertEqual(one.changed(since: blank), CGRect(x: 64, y: 0, width: 36, height: 48))

        let other = AIFrame(shot: shot, width: 50, height: 30, pixels: [UInt8](repeating: 200, count: 50 * 30 * 4))
        XCTAssertEqual(other.changed(since: blank), CGRect(x: 0, y: 0, width: 50, height: 30), "a new size is all new")
    }

    func testReadingOrder() {
        let lines = [AIText.Line(text: "b", frame: CGRect(x: 100, y: 12, width: 40, height: 20)),
                     AIText.Line(text: "c", frame: CGRect(x: 0, y: 50, width: 40, height: 20)),
                     AIText.Line(text: "a", frame: CGRect(x: 0, y: 10, width: 40, height: 20))]
        XCTAssertEqual(AIText.order(lines).map(\.text), ["a", "b", "c"])
    }

    func testToolSchemas() {
        let tools = Dictionary(uniqueKeysWithValues: AITools.all.map { ($0.name, $0) })
        for name in ["elements", "read_text", "wait_for"] {
            XCTAssertEqual(AITools.scope(of: name), .see)
            XCTAssertTrue(tools[name]!.readOnly)
        }
        for name in ["press", "set_value"] {
            XCTAssertEqual(AITools.scope(of: name), .control)
            XCTAssertTrue(tools[name]!.destructive)
            XCTAssertEqual(tools[name]!.inputSchema["required"]?.array?.first, "element")
        }
        // click and scroll take x and y or an element, so neither is required by the schema.
        XCTAssertEqual(tools["click"]!.inputSchema["required"], [])
        XCTAssertNotNil(tools["click"]!.inputSchema["properties"]?["element"])
        XCTAssertNotNil(tools["screenshot"]!.inputSchema["properties"]?["changed_since"])
    }

    // MARK: Sensitive buttons and where element actions may land

    func testSensitiveWordsMatchWholeWords() {
        let list = AISettings.defaultSensitiveWords
        XCTAssertEqual(AIElements.sensitiveMatch("Send", words: list), "Send")
        XCTAssertEqual(AIElements.sensitiveMatch("SEND NOW ⌘↩", words: list), "Send")
        XCTAssertEqual(AIElements.sensitiveMatch("Move to Trash", words: list), "Trash")
        XCTAssertEqual(AIElements.sensitiveMatch("Check out", words: list), "Check Out")
        XCTAssertEqual(AIElements.sensitiveMatch("Pay $12.00", words: list), "Pay")
        XCTAssertNil(AIElements.sensitiveMatch("Sender", words: list), "part of a word doesn't count")
        XCTAssertNil(AIElements.sensitiveMatch("Check", words: list), "half a phrase doesn't count")
        XCTAssertNil(AIElements.sensitiveMatch("Cancel", words: list))
        XCTAssertNil(AIElements.sensitiveMatch("", words: list))
        XCTAssertEqual(AIElements.sensitiveMatch("Launch", words: ["launch"]), "launch", "the person's own words")
    }

    func testOnlyControlsThatActAreSensitive() {
        let list = AISettings.defaultSensitiveWords
        XCTAssertTrue(AIElements.isSensitive(node("AXButton", "Send"), words: list))
        XCTAssertTrue(AIElements.isSensitive(node("AXMenuItem", "Delete"), words: list))
        XCTAssertTrue(AIElements.isSensitive(AINode(role: "AXButton", desc: "Buy now"), words: list), "labelled by its description")
        var div = node("AXGroup", "Submit")
        XCTAssertFalse(AIElements.isSensitive(div, words: list))
        div.actions = ["AXPress"]
        XCTAssertTrue(AIElements.isSensitive(div, words: list), "a web element that can be pressed")
        XCTAssertFalse(AIElements.isSensitive(node("AXStaticText", value: "Delete"), words: list), "text is read, not pressed")
        XCTAssertFalse(AIElements.isSensitive(node("AXButton", "Reply"), words: list))
        XCTAssertFalse(AIElements.isSensitive(node("AXButton", "Send"), words: []), "an empty list asks about nothing")
    }

    func testConfirmingButtonsIsOnByDefaultAndOldFilesKeepIt() throws {
        XCTAssertTrue(AISettings().confirmButtons)
        XCTAssertTrue(AISettings().sensitiveWords.contains("Send"))
        let old = try JSONDecoder().decode(AISettings.self, from: Data(#"{"enabled":true,"allowControl":true}"#.utf8))
        XCTAssertTrue(old.confirmButtons, "settings saved before the check existed get it on")
        XCTAssertEqual(old.sensitiveWords, AISettings.defaultSensitiveWords)
        var off = AISettings()
        off.confirmButtons = false
        let back = try JSONDecoder().decode(AISettings.self, from: JSONEncoder().encode(off))
        XCTAssertFalse(back.confirmButtons)
    }

    func testSetValueIsForTextOnly() {
        XCTAssertTrue(AIElements.settable.contains("AXTextField"))
        XCTAssertTrue(AIElements.settable.contains("AXTextArea"))
        XCTAssertFalse(AIElements.settable.contains("AXSecureTextField"))
        XCTAssertFalse(AIElements.settable.contains("AXCheckBox"), "a checkbox is pressed, so the button check applies")
        XCTAssertFalse(AIElements.settable.contains("AXSlider"))
    }

    func testElementActionsOnlyWhereTheElementIsOnTop() {
        let app: pid_t = 4242
        XCTAssertNil(AIGuard.coverRefusal(top: app, element: app, blocked: []))
        XCTAssertNil(AIGuard.coverRefusal(top: nil, element: app, blocked: []))
        XCTAssertEqual(AIGuard.coverRefusal(top: 4243, element: app, blocked: []),
                       "Something covers that element. Bring its window to the front, then call elements again.")
        XCTAssertEqual(AIGuard.coverRefusal(top: getpid(), element: app, blocked: []),
                       "That's Open0's own window. Only the person at the Mac can use it.", "Open0's panel on top")
        XCTAssertTrue(AIGuard.isOpen0("app.porthole.mac"))
        XCTAssertFalse(AIGuard.isOpen0("com.apple.TextEdit"))
        XCTAssertFalse(AIGuard.isOpen0("app.porthole"), "only Open0's own ids")
    }
}
