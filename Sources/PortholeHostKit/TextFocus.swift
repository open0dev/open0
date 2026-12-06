// SPDX-License-Identifier: Apache-2.0
// Says whether a click from the client landed in something to type in. Only that yes or no
// leaves the Mac, never what the field is or holds. Uses Accessibility where it can; a sandboxed host (the Mac App
// Store build) can't read other apps, so it goes by the pointer's shape instead.

import AppKit
import ApplicationServices
import PortholeCore

final class TextFocus: @unchecked Sendable {
    static var available: Bool { !Sandbox.active && AXIsProcessTrusted() }

    var onChange: (@Sendable (Bool) -> Void)?
    private let queue = DispatchQueue(label: "porthole.textfocus", qos: .userInitiated)
    private var generation = 0
    private var last: AXUIElement?

    struct Found: Equatable {
        var role: String?
        var editableWeb = false
        var containsClick = false
        var isNew = false
    }

    /// Nil = the click says nothing about typing.
    static func typing(_ f: Found) -> Bool? {
        let editable = ["AXTextField", "AXTextArea", "AXComboBox"].contains(f.role ?? "") || f.editableWeb
        guard editable else { return false }
        // A field can keep the focus while something else, such as a button, is clicked.
        return f.containsClick || f.isNew ? true : nil
    }

    func clicked(at point: CGPoint) {
        queue.async { [self] in
            generation += 1
            let mine = generation
            // Apps move the focus a little after the click; windows and web pages take longer.
            for delay in [0.15, 0.5] {
                queue.asyncAfter(deadline: .now() + delay) { [self] in
                    guard mine == generation else { return }
                    if check(point) == true { generation += 1 }
                }
            }
        }
    }

    func stop() { queue.async { self.generation += 1; self.onChange = nil } }

    private func check(_ point: CGPoint) -> Bool? {
        if LockScreen.isLocked { onChange?(true); return true }      // the password box
        guard Self.available else {
            // An I-beam under the pointer after a click means text. It can also be text that can only be selected,
            // so this only ever opens the keyboard: closing it on any other shape would close it after a Send button.
            guard let now = NSCursor.currentSystem, Self.isIBeam(hotSpot: now.hotSpot, size: now.image.size) else { return nil }
            onChange?(true)
            return true
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.4)
        guard let element = Self.element(system, kAXFocusedUIElementAttribute) else {
            // Electron apps describe their contents only once asked to.
            if let app = NSWorkspace.shared.frontmostApplication {
                let a = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(a, 0.4)
                AXUIElementSetAttributeValue(a, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
            return nil
        }
        AXUIElementSetMessagingTimeout(element, 0.4)
        var found = Found()
        found.role = Self.value(element, kAXRoleAttribute) as? String
        found.editableWeb = Self.element(element, "AXEditableAncestor") != nil
        found.containsClick = Self.frame(element)?.insetBy(dx: -4, dy: -4).contains(point) ?? false
        found.isNew = last.map { !CFEqual($0, element) } ?? false
        last = element
        let result = Self.typing(found)
        if let result { onChange?(result) }
        return result
    }

    /// Whether a pointer is the text I-beam, at any pointer size (Accessibility › Display can enlarge it).
    static func isIBeam(hotSpot: CGPoint, size: CGSize) -> Bool {
        [NSCursor.iBeam, NSCursor.iBeamCursorForVerticalLayout].contains { beam in
            let s = beam.image.size
            guard s.width > 0, s.height > 0, size.width > 0 else { return false }
            let scale = size.width / s.width
            return abs(size.height - s.height * scale) < 0.75
                && abs(hotSpot.x - beam.hotSpot.x * scale) < 0.75 && abs(hotSpot.y - beam.hotSpot.y * scale) < 0.75
        }
    }

    private static func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = value(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
