// SPDX-License-Identifier: Apache-2.0
// The controls and text of a window, read with the Accessibility API, so an AI app can act on named controls
// instead of reading pixels (docs/AI-NEXT.md, Part 1). Password fields are listed without their values.

import AppKit
import ApplicationServices
import Foundation

/// One element as read from Accessibility. Plain data, so listing and pruning can be tested without AX.
struct AINode: Equatable, Sendable {
    var role: String
    var subrole: String? = nil
    var title: String? = nil
    var desc: String? = nil
    var placeholder: String? = nil
    var value: String? = nil
    var enabled = true
    var focused = false
    var hidden = false
    /// Global points, top-left origin, as CGEvent uses them.
    var frame: CGRect = .zero
    var actions: [String] = []
    var depth = 0

    var secure: Bool { subrole == "AXSecureTextField" || role == "AXSecureTextField" }

    /// The words a person would use for it.
    var label: String {
        for s in [title, desc, placeholder] { if let s, !s.trimmed.isEmpty { return s.trimmed } }
        if role == "AXStaticText" || role == "AXHeading", let value, !secure { return value.trimmed }
        return ""
    }

    /// The value worth showing: never a password, never the label again.
    var shownValue: String? {
        guard !secure, let value, role != "AXStaticText", role != "AXHeading" else { return nil }
        return value
    }

    var kind: String { AIElements.kind(role: role, subrole: subrole) }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum AIElements {
    static let defaultLimit = 250
    static let maxLimit = 1000
    static let maxVisited = 8000
    static let maxDepth = 60

    /// Roles a person can act on or read. Containers (groups, scroll areas, splits, tables) are walked, not listed.
    static let listed: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField", "AXSearchField", "AXLink", "AXMenuItem",
        "AXMenuBarItem", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXRow", "AXCell",
        "AXStaticText", "AXHeading", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXTab", "AXImage",
        "AXColorWell", "AXDateField", "AXTimeField", "AXSegmentedControl", "AXStepper", "AXSwitch", "AXToggle",
    ]
    /// Never listed and never walked into.
    static let skipped: Set<String> = ["AXScrollBar", "AXValueIndicator", "AXGrowArea", "AXSplitter", "AXRuler"]

    static func kind(role: String, subrole: String?) -> String {
        switch subrole {
        case "AXSecureTextField": return "password field"
        case "AXSearchField": return "search field"
        case "AXTabButton": return "tab"
        case "AXCloseButton": return "close button"
        case "AXMinimizeButton": return "minimize button"
        case "AXFullScreenButton", "AXZoomButton": return "zoom button"
        case "AXSwitch", "AXToggle": return "switch"
        default: break
        }
        switch role {
        case "AXButton": return "button"
        case "AXTextField": return "text field"
        case "AXTextArea": return "text area"
        case "AXSecureTextField": return "password field"
        case "AXSearchField": return "search field"
        case "AXLink": return "link"
        case "AXMenuItem", "AXMenuBarItem": return "menu item"
        case "AXMenuButton": return "menu button"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio button"
        case "AXPopUpButton": return "pop-up button"
        case "AXComboBox": return "combo box"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXStaticText": return "text"
        case "AXHeading": return "heading"
        case "AXSlider": return "slider"
        case "AXIncrementor", "AXStepper": return "stepper"
        case "AXDisclosureTriangle": return "disclosure triangle"
        case "AXImage": return "image"
        case "AXDateField", "AXTimeField": return "date field"
        default: return role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role.lowercased()
        }
    }

    /// Whether a node is worth listing, inside a window of `clip`. `parentLabel` drops text that only repeats
    /// the label of the control it sits in.
    static func keep(_ n: AINode, clip: CGRect, parentLabel: String?) -> Bool {
        guard !n.hidden, n.frame.width >= 1, n.frame.height >= 1, n.frame.intersects(clip) else { return false }
        guard listed.contains(n.role) else { return false }
        let label = n.label
        switch n.role {
        case "AXStaticText", "AXHeading":
            return !label.isEmpty && label != parentLabel
        case "AXImage":
            return !label.isEmpty
        case "AXRow", "AXCell":
            // Rows and cells are listed when they say something or can be picked; their text is listed inside.
            return !label.isEmpty || n.actions.contains("AXPress")
        default:
            return true
        }
    }

    static func matches(_ n: AINode, _ query: String) -> Bool {
        let q = query.lowercased()
        return n.label.lowercased().contains(q) || (n.shownValue?.lowercased().contains(q) ?? false)
            || n.kind.contains(q)
    }

    /// One line per element, as the model sees it.
    static func line(id: Int, _ n: AINode, center: CGPoint, size: CGSize, note: String = "") -> String {
        var s = "#\(id) \(n.kind)"
        let label = n.label
        if !label.isEmpty { s += " \u{201C}\(clip(label, 120))\u{201D}" }
        if let v = n.shownValue {
            s += v.count > 200 ? " value \u{201C}\(clip(v, 200))\u{201D} (\(v.count) characters)" : " value \u{201C}\(v)\u{201D}"
        }
        if n.focused { s += " focused" }
        if !n.enabled { s += " disabled" }
        s += " at \(Int(center.x.rounded())),\(Int(center.y.rounded())) \(Int(size.width.rounded()))×\(Int(size.height.rounded()))"
        return s + note
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n - 1)) + "…" : one
    }

    /// Roles whose text `set_value` may replace. Not checkboxes, sliders or pop-ups: those are pressed.
    static let settable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Roles that act when pressed, for the sensitive-button check. Anything else counts when it has AXPress.
    static let pressable: Set<String> = ["AXButton", "AXMenuItem", "AXMenuBarItem", "AXLink", "AXMenuButton", "AXPopUpButton",
                                         "AXCell", "AXRow"]

    /// The words of a label, lowercased, letters and digits only: "Send ⌘↩" is ["send"].
    static func words(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The sensitive word or phrase a label contains as whole words ("Send Now" yes, "Sender" no), if any.
    static func sensitiveMatch(_ label: String, words list: [String]) -> String? {
        let label = words(label)
        guard !label.isEmpty else { return nil }
        for phrase in list {
            let p = words(phrase)
            guard !p.isEmpty, p.count <= label.count else { continue }
            for i in 0...(label.count - p.count) where Array(label[i..<(i + p.count)]) == p { return phrase }
        }
        return nil
    }

    /// Whether pressing `n` needs the person's yes first. Only controls that act, and only by their label.
    static func isSensitive(_ n: AINode, words list: [String]) -> Bool {
        guard pressable.contains(n.role) || n.actions.contains("AXPress"), !n.secure else { return false }
        return sensitiveMatch(n.label, words: list) != nil
    }

    /// The AX action for a `press` action name.
    static func axAction(_ name: String?) -> [String] {
        switch name ?? "press" {
        case "press": return ["AXPress", "AXConfirm", "AXPick", "AXOpen"]
        case "show_menu": return ["AXShowMenu"]
        case "increment": return ["AXIncrement"]
        case "decrement": return ["AXDecrement"]
        case "confirm": return ["AXConfirm"]
        case "cancel": return ["AXCancel"]
        default: return []
        }
    }
}

// MARK: - Reading Accessibility

/// A live element, with what was read from it when it was listed.
struct AIElementRef: @unchecked Sendable {
    var element: AXUIElement
    var node: AINode
    var pid: pid_t
}

/// What `elements` saw: the ids it handed out stay valid until the next call or until their window goes.
struct AIElementList: @unchecked Sendable {
    var app: String
    var pid: pid_t
    var window: AXUIElement?
    var windowTitle: String
    var windowFrame: CGRect
    /// Index 0 is id 1.
    var refs: [AIElementRef]
    var total: Int
}

enum AXRead {
    static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                             kAXPlaceholderValueAttribute, kAXValueAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
                             "AXHidden", kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute] as [CFString]

    static func app(pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        return app
    }

    static func attribute(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    /// The window an AI app means: the app's focused window, else its main window, else its first.
    static func window(of app: AXUIElement) -> AXUIElement? {
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let w = attribute(app, name as String), CFGetTypeID(w) == AXUIElementGetTypeID() {
                return (w as! AXUIElement)
            }
        }
        if let ws = attribute(app, kAXWindowsAttribute as String) as? [AXUIElement] { return ws.first }
        return nil
    }

    /// The element's window, if it says.
    static func window(containing e: AXUIElement) -> AXUIElement? {
        guard let w = attribute(e, kAXWindowAttribute as String), CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
        return (w as! AXUIElement)
    }

    static func parent(_ e: AXUIElement) -> AXUIElement? {
        guard let p = attribute(e, kAXParentAttribute as String), CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
        return (p as! AXUIElement)
    }

    /// The element of app `pid` under a global point, as a click there would reach it.
    static func element(at p: CGPoint, pid: pid_t) -> AXUIElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app(pid: pid), Float(p.x), Float(p.y), &hit) == .success else { return nil }
        return hit
    }

    /// The sensitive control under a point and its label, looking up a few parents: a click on the text inside
    /// a Send button presses Send.
    static func sensitive(at p: CGPoint, pid: pid_t, words list: [String]) -> (node: AINode, label: String)? {
        var e = element(at: p, pid: pid)
        for depth in 0..<4 {
            guard let cur = e else { return nil }
            let (n, _) = read(cur, depth: depth)
            if AIElements.isSensitive(n, words: list) { return (n, n.label) }
            e = parent(cur)
        }
        return nil
    }

    /// Whether an element still answers, as a stale id must not act somewhere else.
    static func alive(_ e: AXUIElement) -> Bool {
        var v: CFTypeRef?
        let r = AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v)
        return r == .success
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attribute(e, kAXPositionAttribute as String), let s = attribute(e, kAXSizeAttribute as String) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// One element's attributes in one round trip, and its children.
    static func read(_ e: AXUIElement, depth: Int) -> (AINode, [AXUIElement]) {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attributes as CFArray, [], &values) == .success,
              let list = values as? [AnyObject], list.count == attributes.count else {
            return (AINode(role: "AXUnknown", depth: depth), [])
        }
        func string(_ i: Int) -> String? {
            if let s = list[i] as? String { return s }
            if let a = list[i] as? NSAttributedString { return a.string }
            return nil
        }
        func bool(_ i: Int) -> Bool? { (list[i] as? NSNumber)?.boolValue }
        var n = AINode(role: string(0) ?? "AXUnknown", depth: depth)
        n.subrole = string(1)
        n.title = string(2)
        n.desc = string(3)
        n.placeholder = string(4)
        if n.subrole != "AXSecureTextField" && n.role != "AXSecureTextField" {
            if let s = string(5) { n.value = s }
            else if let num = list[5] as? NSNumber, CFGetTypeID(num) != AXValueGetTypeID() { n.value = num.stringValue }
        }
        n.enabled = bool(6) ?? true
        n.focused = bool(7) ?? false
        n.hidden = bool(8) ?? false
        var point = CGPoint.zero, size = CGSize.zero
        if CFGetTypeID(list[9]) == AXValueGetTypeID(), AXValueGetType(list[9] as! AXValue) == .cgPoint,
           CFGetTypeID(list[10]) == AXValueGetTypeID(), AXValueGetType(list[10] as! AXValue) == .cgSize {
            AXValueGetValue(list[9] as! AXValue, .cgPoint, &point)
            AXValueGetValue(list[10] as! AXValue, .cgSize, &size)
        }
        n.frame = CGRect(origin: point, size: size)
        let children = (list[11] as? [AXUIElement]) ?? []
        if listedOrActionable(n.role) {
            var names: CFArray?
            if AXUIElementCopyActionNames(e, &names) == .success { n.actions = (names as? [String]) ?? [] }
        }
        return (n, children)
    }

    private static func listedOrActionable(_ role: String) -> Bool { AIElements.listed.contains(role) }

    /// Walks a window depth first, in reading order, keeping what `AIElements.keep` lists.
    static func walk(window: AXUIElement, pid: pid_t, query: String?, limit: Int) -> (refs: [AIElementRef], total: Int) {
        let clip = frame(window) ?? .infinite
        var refs: [AIElementRef] = []
        var total = 0
        var visited = 0
        func visit(_ e: AXUIElement, depth: Int, parentLabel: String?) {
            guard visited < AIElements.maxVisited, depth <= AIElements.maxDepth else { return }
            visited += 1
            let (n, children) = read(e, depth: depth)
            guard !AIElements.skipped.contains(n.role), !n.hidden else { return }
            var label = parentLabel
            if AIElements.keep(n, clip: clip, parentLabel: parentLabel) {
                if query.map({ AIElements.matches(n, $0) }) ?? true {
                    total += 1
                    if refs.count < limit { refs.append(AIElementRef(element: e, node: n, pid: pid)) }
                }
                if !n.label.isEmpty { label = n.label }
            }
            for c in children { visit(c, depth: depth + 1, parentLabel: label) }
        }
        visit(window, depth: 0, parentLabel: nil)
        return (refs, total)
    }
}
