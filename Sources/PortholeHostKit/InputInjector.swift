// SPDX-License-Identifier: Apache-2.0
// Turns client InputEvents into real macOS mouse/keyboard events (CGEvent).
// Requires the Accessibility permission for the process (System Settings ›
// Privacy & Security › Accessibility).

import ApplicationServices
import CoreGraphics
import Foundation
import PortholeCore

public final class InputInjector {
    var displayID: CGDirectDisplayID = CGMainDisplayID()

    private let source = CGEventSource(stateID: .hidSystemState)
    private var position: CGPoint = CGEvent(source: nil)?.location ?? .zero
    private var buttonsDown: Set<MouseButton> = []
    private var keysDown: Set<UInt16> = []          // mac virtual key codes
    private var flags: CGEventFlags = []
    private var scrollRemainder = CGPoint.zero

    // CGEventField raw values (kCGScrollWheelEventScrollPhase / MomentumPhase).
    private let scrollPhaseField = CGEventField(rawValue: 99)!
    private let momentumPhaseField = CGEventField(rawValue: 123)!

    public static func hasAccessibility(prompt: Bool) -> Bool {
        // A sandboxed app may post events but can't use the rest of Accessibility.
        if Sandbox.active { return prompt ? CGRequestPostEventAccess() : CGPreflightPostEventAccess() }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    /// Keeps events in order and lets a press last long enough for apps to notice.
    /// A left click was sent here. Called on the input queue.
    var onClick: ((CGPoint) -> Void)?
    private let queue = DispatchQueue(label: "porthole.input", qos: .userInteractive)
    private let holdMicros: UInt32 = 30_000
    private var pressedAt: [MouseButton: DispatchTime] = [:]
    private var eventNumber: Int64 = 0
    /// Time of our last move: until macOS has applied it, our own position is the newer one.
    private var movedAt = DispatchTime(uptimeNanoseconds: 0)

    func handle(_ event: InputEvent) {
        queue.async { self.perform(event) }
    }

    private var wokeAt = DispatchTime(uptimeNanoseconds: 0)
    /// Kept only while the lock screen is up.
    private var lockKeys: [Character: KeyStrokes.Stroke]?

    private func perform(_ event: InputEvent) {
        if event != .releaseAll, DispatchTime.now().uptimeNanoseconds &- wokeAt.uptimeNanoseconds > 2_000_000_000 {
            wokeAt = .now()
            if Display.isAsleep { Display.wake() }
            if !LockScreen.isLocked { lockKeys = nil }
        }
        switch event {
        case let .pointerMove(x, y):
            let b = CGDisplayBounds(displayID)
            position = CGPoint(x: b.minX + clamp01(x) * (b.width - 1), y: b.minY + clamp01(y) * (b.height - 1))
            postMove()

        case let .pointerDelta(dx, dy):
            let current = CGEvent(source: nil)?.location ?? position
            let b = CGDisplayBounds(displayID)
            position = CGPoint(x: min(max(current.x + dx, b.minX), b.maxX - 1),
                               y: min(max(current.y + dy, b.minY), b.maxY - 1))
            postMove()

        case let .button(button, down, clickCount):
            postButton(button, down: down, clickCount: max(1, clickCount))

        case let .scroll(dx, dy, phase):
            postScroll(dx: dx, dy: dy, phase: phase)

        case let .key(usage, down):
            postKey(hidUsage: usage, down: down)

        case let .text(text):
            postText(text)

        case .releaseAll:
            releaseAll()
        }
    }

    // MARK: Mouse

    private func postMove() {
        movedAt = .now()
        let type: CGEventType
        let button: CGMouseButton
        if buttonsDown.contains(.left) { type = .leftMouseDragged; button = .left }
        else if buttonsDown.contains(.right) { type = .rightMouseDragged; button = .right }
        else if buttonsDown.contains(.middle) { type = .otherMouseDragged; button = .center }
        else { type = .mouseMoved; button = .left }
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: button) else { return }
        e.flags = flags
        send(e)
    }

    private func postButton(_ button: MouseButton, down: Bool, clickCount: Int) {
        let type: CGEventType
        let cgButton: CGMouseButton
        switch button {
        case .left: type = down ? .leftMouseDown : .leftMouseUp; cgButton = .left
        case .right: type = down ? .rightMouseDown : .rightMouseUp; cgButton = .right
        case .middle: type = down ? .otherMouseDown : .otherMouseUp; cgButton = .center
        }
        if down {
            // The Mac's own mouse may have moved the pointer since our last event.
            if DispatchTime.now().uptimeNanoseconds - movedAt.uptimeNanoseconds > 150_000_000,
               let current = CGEvent(source: nil)?.location { position = current }
            buttonsDown.insert(button)
            pressedAt[button] = .now()
            eventNumber += 1
        } else {
            guard buttonsDown.remove(button) != nil else { return }
            if let t = pressedAt.removeValue(forKey: button) {
                let held = (DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1000
                if held < holdMicros { usleep(holdMicros - UInt32(held)) }
            }
        }
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: cgButton) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        e.flags = flags
        send(e)
        if button == .left, !down { onClick?(position) }
    }

    /// dy > 0: fingers moved down → reveal content above (natural scrolling).
    private func postScroll(dx: Double, dy: Double, phase: ScrollPhase) {
        // A huge value from the other end would not fit an Int32.
        func sane(_ v: Double) -> Double { v.isFinite ? min(max(v, -100_000), 100_000) : 0 }
        let totalX = sane(sane(dx) + scrollRemainder.x), totalY = sane(sane(dy) + scrollRemainder.y)
        let ix = Int32(totalX.rounded(.towardZero)), iy = Int32(totalY.rounded(.towardZero))
        scrollRemainder = CGPoint(x: totalX - Double(ix), y: totalY - Double(iy))
        if phase == .ended { scrollRemainder = .zero }

        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: iy, wheel2: ix, wheel3: 0) else { return }
        switch phase {
        case .began: e.setIntegerValueField(scrollPhaseField, value: 1)
        case .changed: e.setIntegerValueField(scrollPhaseField, value: 2)
        case .ended: e.setIntegerValueField(scrollPhaseField, value: 4)
        case .momentum: e.setIntegerValueField(momentumPhaseField, value: 2)
        }
        e.location = position
        e.flags = flags
        send(e)
    }

    // MARK: Keyboard

    private func postKey(hidUsage: UInt16, down: Bool) {
        guard let code = KeyMap.macKeyCode(forHIDUsage: hidUsage) else { return }

        if KeyMap.isModifier(hidUsage: hidUsage) || code == 0x39 {
            updateFlags(macCode: code, down: down)
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
            e.type = .flagsChanged
            e.flags = flags
            send(e)
        } else {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
            e.flags = flags.union(Self.keyFlags(macCode: code))
            send(e)
        }
        if down { keysDown.insert(code) } else { keysDown.remove(code) }
    }

    /// The flags a real keyboard adds to this key. Without them Control-Up (Mission
    /// Control), Control-Down (App Exposé) and Control-Left/Right (Spaces) do nothing.
    static func keyFlags(macCode: UInt16) -> CGEventFlags {
        var extra: CGEventFlags = []
        if KeyMap.carriesFnFlag(macKeyCode: macCode) { extra.insert(.maskSecondaryFn) }
        if KeyMap.isArrow(macKeyCode: macCode) { extra.insert(.maskNumericPad) }
        return extra
    }

    private func updateFlags(macCode: UInt16, down: Bool) {
        let flag: CGEventFlags
        switch macCode {
        case 0x37, 0x36: flag = .maskCommand
        case 0x38, 0x3C: flag = .maskShift
        case 0x3A, 0x3D: flag = .maskAlternate
        case 0x3B, 0x3E: flag = .maskControl
        case 0x39:
            if down { flags.formSymmetricDifference(.maskAlphaShift) }   // Caps Lock toggles
            return
        default: return
        }
        if down { flags.insert(flag) } else { flags.remove(flag) }
    }

    /// The lock screen's password box needs real keys. False = not all of them exist here.
    private func typeOnLockScreen(_ text: String) -> Bool {
        let keys = lockKeys ?? KeyStrokes.current()
        lockKeys = keys
        let strokes = text.compactMap { keys[$0] }
        guard strokes.count == text.count else { return false }
        strokes.forEach(strike)
        return true
    }

    private func strike(_ s: KeyStrokes.Stroke) {
        var held: [(CGKeyCode, CGEventFlags)] = []
        if s.shift { held.append((0x38, .maskShift)) }
        if s.option { held.append((0x3A, .maskAlternate)) }
        var mask = CGEventFlags()
        for (code, flag) in held {
            mask.insert(flag)
            modifier(code, down: true, mask)
        }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: s.code, keyDown: down)
            e?.flags = mask
            send(e)
        }
        for (code, flag) in held.reversed() {
            mask.remove(flag)
            modifier(code, down: false, mask)
        }
    }

    /// A saved password, then Return. Only into the lock screen: checked before every key.
    func unlock(_ password: String, done: @escaping @Sendable (UnlockResult.Outcome) -> Void) {
        queue.async { [self] in
            guard LockScreen.isShowing else { return done(.notLocked) }
            releaseAll()
            Display.wake()
            let keys = KeyStrokes.current()
            let strokes = password.compactMap { keys[$0] }
            guard strokes.count == password.count else { return done(.cantType) }
            usleep(800_000)                                     // the lock screen wakes up slowly
            let press: (KeyStrokes.Stroke) -> Void = { [self] in strike($0); usleep(12_000) }
            func tap(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                    e?.flags = flags
                    send(e)
                }
            }
            let shown = { LockScreen.isShowing }
            // Shift brings up the password box without typing. Then anything half typed is cleared.
            let prepare: [() -> Void] = [
                { [self] in modifier(0x38, down: true, .maskShift); modifier(0x38, down: false, []); usleep(400_000) },
                { [self] in modifier(0x37, down: true, .maskCommand); tap(0x00, .maskCommand); modifier(0x37, down: false, []) },
                { tap(0x33); usleep(100_000) },
            ]
            guard Unlocker.type(prepare, isLocked: shown, press: { $0() }), Unlocker.type(strokes, isLocked: shown, press: press),
                  shown() else { return done(LockScreen.isLocked ? .refused : .notLocked) }
            tap(0x24)
            for _ in 0..<80 {
                usleep(100_000)
                if !LockScreen.isLocked { return done(.unlocked) }
            }
            done(.wrongPassword)
        }
    }

    private func modifier(_ code: CGKeyCode, down: Bool, _ mask: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.type = .flagsChanged
        e.flags = mask
        send(e)
    }

    private func postText(_ text: String) {
        if LockScreen.isLocked, typeOnLockScreen(text) { return }
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 20, units.count)])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
                send(e)
            }
            i += 20
        }
    }

    // MARK: Safety

    /// Called on disconnect so nothing stays "stuck" down on the Mac.
    func releaseEverything() {
        queue.sync { releaseAll() }
    }

    /// Returns once everything handed to `handle` has been posted.
    func waitUntilDone() {
        queue.sync {}
    }

    private func releaseAll() {
        for code in keysDown {
            send(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false))
        }
        keysDown.removeAll()
        for button in buttonsDown {
            postButton(button, down: false, clickCount: 1)
        }
        buttonsDown.removeAll()
        flags = []
    }

    private func clamp01(_ v: Double) -> Double { min(max(v, 0), 1) }

    /// Stamped on every event this injector posts, so a watcher can tell them from the person's own.
    var marker: Int64 = 0

    /// When any injector last posted an event: the remote's input, which doesn't count as someone at the Mac.
    static let lastPost = LockedValue(Date.distantPast)

    private func send(_ e: CGEvent?) {
        guard let e else { return }
        Self.lastPost.withLock { $0 = Date() }
        if marker != 0 { e.setIntegerValueField(.eventSourceUserData, value: marker) }
        e.post(tap: .cghidEventTap)
    }
}
