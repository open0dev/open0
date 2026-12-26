// SPDX-License-Identifier: Apache-2.0
// The video view plus everything that turns touches, Pencil, trackpad/mouse and
// keyboards into InputEvents for the Mac.
//
//  Trackpad mode (iPhone default)          Touch mode (iPad default)
//  1-finger drag  move cursor              1-finger drag  drag (click-and-hold)
//  tap            click                    tap            click where you tap
//  2-finger tap   right-click              long press     right-click
//  2-finger drag  scroll                   2-finger drag  scroll
//  tap, then drag drag                     Pencil/pointer hover moves the cursor
//  Both: pinch zooms the picture, 3-finger drag moves around it. Zoomed in, the
//  trackpad pointer is tracked here and the picture follows it. On a slow connection the
//  trackpad pointer is tracked here too, and drawn at once (PointerEcho).
//
//  Hardware keyboards send physical keys (HID usages); the soft keyboard sends text.

import AVFoundation
import PortholeCore
import UIKit

final class InputSurfaceView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    var onEvent: ((InputEvent) -> Void)?
    var mode: PointerMode = .trackpad {
        didSet {
            // Folding mid-drag changes the mode; never leave the Mac's button held.
            guard mode != oldValue else { return }
            endEcho()
            if dragging { endDrag() }
        }
    }
    private var dragging = false
    var onZoom: ((CGFloat) -> Void)?
    /// How much of this view the on-screen keyboard covers (0 when hidden, or only the small bar a hardware keyboard leaves).
    var onKeyboardHeight: ((CGFloat) -> Void)?
    private var zoom = ScreenZoom()
    /// Where the Mac's pointer is on the picture, when we placed it there.
    private var pointer: CGPoint?
    private var lastPinch: CGPoint = .zero
    private var lastPinchScale: CGFloat = 1
    private var pinchTouches = 0
    // Surprises (EasterEggs.swift): drawn here only, never sent to the Mac.
    private var pinchStart: ScreenZoom?
    private var zeroPlayed = false
    private var fiveStart: ScreenZoom?
    private weak var touchWatcher: TouchWatcher?
    private var swipeCode = SwipeCode()
    private var pictureSwipe: CGPoint = .zero
    private var swipeSpoiled = false
    private var comet: CometTrail?
    private var keyboardHeight: CGFloat = 0
    /// Half folded: the picture stays in the upper half, and the lower half is the trackpad.
    var laptop = false { didSet { if laptop != oldValue { setNeedsLayout() } } }
    /// How late the picture is, in ms (a round trip). Nil when unknown.
    var lag: () -> Int? = { nil }
    /// The computer can leave its own pointer out of the picture, so the drawn one isn't followed by a late twin.
    var canHidePointer: () -> Bool = { false }
    var onPointerInPicture: ((Bool) -> Void)?
    private var pictureHidesPointer = false
    private var idle: DispatchWorkItem?
    private let echo = PointerEcho()
    private var slow = false
    /// This finger places the pointer (we know where it is) instead of nudging it from wherever it is.
    private var placing = false
    /// On-screen buttons held down now.
    private var holding: Set<MouseButton> = []
    /// The on-screen trackpad panel, when shown. Touches on its pad act as a trackpad in either mode.
    var trackpad: CGRect? {
        didSet {
            guard trackpad != oldValue else { return }
            if startedOnPad { endDrag() }
            setNeedsLayout()
        }
    }
    private var startedOnPad = false
    /// A Pencil, mouse or trackpad points at a place in either mode.
    private var pointing = false
    private var activeMode: PointerMode { startedOnPad ? .trackpad : pointing ? .direct : mode }
    private weak var pinchGesture: UIPinchGestureRecognizer?
    private weak var scrollGesture: UIPanGestureRecognizer?
    let renderer: VideoRenderer

    // Click tracking for double/triple clicks.
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private var clickCount = 1
    private var lastPan: CGPoint = .zero
    private var lastScroll: CGPoint = .zero
    private var tapThenDrag = false
    private var lastTapTime: TimeInterval = 0
    private var heldModifiers: Set<UInt16> = []
    private var lastTouchType: UITouch.TouchType = .direct

    init(renderer: VideoRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        layer.addSublayer(renderer.layer)
        layer.addSublayer(echo.layer)
        isMultipleTouchEnabled = true
        setUpGestures()
        setUpAccessibility()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        comet?.layer.frame = bounds
        updateZoomSpace()
        if let pointer { zoom.reveal(pointer) }
        placePicture()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func updateZoomSpace() {
        zoom.video = renderer.videoSize
        let s = safeAreaInsets
        if laptop {
            zoom.view = CGRect(x: bounds.minX, y: bounds.minY + s.top, width: bounds.width, height: max(bounds.height / 2 - s.top, 1))
            zoom.covered = .zero
            return
        }
        // Room for the controls at the top and the click buttons or keyboard at the bottom.
        if let trackpad, keyboardHeight == 0,
           let space = TrackpadLayout.pictureSpace(beside: trackpad, in: bounds.size, top: s.top + 48, bottom: s.bottom) {
            zoom.view = space
            zoom.covered = UIEdgeInsets(top: 0, left: s.left, bottom: 0, right: s.right)
            return
        }
        let top = s.top + 48, keyboard = keyboardHeight + 56
        if keyboardHeight > 0, bounds.height > bounds.width, bounds.height - top - keyboard > 100 {
            // Upright: the whole picture moves above the keyboard.
            zoom.view = CGRect(x: bounds.minX, y: bounds.minY + top, width: bounds.width, height: bounds.height - top - keyboard)
            zoom.covered = UIEdgeInsets(top: 0, left: s.left, bottom: 0, right: s.right)
        } else {
            zoom.view = bounds
            zoom.covered = UIEdgeInsets(top: top, left: s.left, bottom: max(s.bottom + 72, keyboardHeight > 0 ? keyboard : 0), right: s.right)
        }
    }

    private func placePicture() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.layer.frame = zoom.layerFrame
        CATransaction.commit()
        placeEcho()
    }

    private func placeEcho() {
        if let pointer { echo.place(zoom.location(of: pointer)) }
    }

    @objc private func keyboardMoved(_ n: Notification) {
        var h: CGFloat = 0
        if n.name != UIResponder.keyboardWillHideNotification, let window,
           let end = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
            let frame = convert(window.convert(end, from: window.screen.coordinateSpace), from: window)
            h = max(0, min(bounds.maxY - frame.minY, bounds.height))
        }
        guard h != keyboardHeight else { return }
        keyboardHeight = h
        onKeyboardHeight?(h)
        let time = n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        updateZoomSpace()
        if let pointer { zoom.reveal(pointer) }
        CATransaction.begin()
        CATransaction.setAnimationDuration(time)
        renderer.layer.frame = zoom.layerFrame
        CATransaction.commit()
        placeEcho()
    }

    /// The rectangle the (aspect-fit) video occupies inside this view.
    private var videoRect: CGRect {
        zoom.video = renderer.videoSize
        return zoom.picture
    }

    // MARK: Zoom

    /// For the on-screen button: zooms toward the pointer, or the middle.
    func setZoom(_ scale: CGFloat) {
        updateZoomSpace()
        let at = pointer.map(zoom.location) ?? CGPoint(x: zoom.view.midX, y: zoom.view.midY)
        zoom.zoom(to: scale, from: at, to: at)
        if let pointer { zoom.reveal(pointer) }
        zoomChanged()
        showPointer()
    }

    private func zoomChanged() {
        placePicture()
        onZoom?(zoom.scale)
    }

    /// Zoomed in, a trackpad click must not land somewhere out of sight, so the pointer comes along.
    private func showPointer() {
        guard activeMode == .trackpad, zoom.isZoomed, !dragging else { return }
        let seen = zoom.visible
        if let pointer, seen.contains(zoom.location(of: pointer)) { return }
        movePointer(to: zoom.point(at: CGPoint(x: seen.midX, y: seen.midY)))
    }

    private func movePointer(to p: CGPoint) {
        pointer = p
        onEvent?(.pointerMove(x: Double(p.x), y: Double(p.y)))
        guard activeMode == .trackpad else { return }
        let ms = lag()
        slow = PointerEcho.wanted(lag: ms, before: slow)
        placeEcho()
        guard slow else { return endEcho() }
        guard canHidePointer() else { return echo.show(for: PointerEcho.linger(lag: ms)) }
        if !pictureHidesPointer {
            pictureHidesPointer = true
            onPointerInPicture?(false)
        }
        // Once it rests, the computer's own comes back (it also shows its shape), and ours goes when that has arrived.
        echo.show(for: 60)
        idle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            showPointerInPicture()
            echo.show(for: PointerEcho.linger(lag: lag()))
        }
        idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func showPointerInPicture() {
        idle?.cancel()
        idle = nil
        guard pictureHidesPointer else { return }
        pictureHidesPointer = false
        onPointerInPicture?(true)
    }

    private func endEcho() {
        showPointerInPicture()
        echo.hide()
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            updateZoomSpace()
            lastPinch = p
            lastPinchScale = g.scale
            pinchTouches = g.numberOfTouches
            pinchStart = zoom
            zeroPlayed = touchWatcher?.five.fired ?? false
        case .changed where zeroPlayed:
            return
        case .changed:
            // The middle jumps when a finger is added or lifted.
            if g.numberOfTouches != pinchTouches { pinchTouches = g.numberOfTouches; lastPinch = p }
            zoom.zoom(to: zoom.scale * g.scale / max(lastPinchScale, 0.01), from: lastPinch, to: p)
            lastPinch = p
            lastPinchScale = g.scale
            zoomChanged()
        default:
            if !zeroPlayed, zoom.scale < 1.08 { zoom.reset() }
            zoomChanged()
            showPointer()
        }
    }

    /// Five fingers spreading: the picture becomes a 0 and opens again, and the zoom stays as it was.
    private func playZero() {
        guard Surprises.enabled, !UIAccessibility.isReduceMotionEnabled else { return }
        zeroPlayed = true
        if let fiveStart { zoom = fiveStart }
        zoomChanged()
        ZeroEffect.play(on: renderer.layer, tint: tintColor)
    }

    @objc private func onMovePicture(_ g: UIPanGestureRecognizer) {
        if g.state == .began { pictureSwipe = .zero; swipeSpoiled = false }
        // Five fingers down: the hand is making a 0, not moving the picture or entering the swipe code.
        let five = touchWatcher?.five.fired == true || g.numberOfTouches >= FiveSpread.fingers
        if five { swipeSpoiled = true }
        let t = five ? .zero : g.translation(in: self)
        pictureSwipe.x += t.x
        pictureSwipe.y += t.y
        zoom.pan(by: t)
        g.setTranslation(.zero, in: self)
        placePicture()
        if g.state == .ended || g.state == .cancelled { showPointer() }
        if g.state == .ended, Surprises.enabled, !swipeSpoiled, let d = SwipeCode.direction(of: pictureSwipe),
           swipeCode.add(d, at: CACurrentMediaTime()) {
            toggleComet()
        }
    }

    /// The swipe code turns a comet trail behind your finger on or off, for this session.
    private func toggleComet() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if let comet {
            comet.layer.removeFromSuperlayer()
            self.comet = nil
            return
        }
        let c = CometTrail(color: tintColor)
        c.layer.frame = bounds
        layer.addSublayer(c.layer)
        comet = c
    }

    // Three fingers would otherwise mean undo, copy or paste.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        // Two fingers: whichever of spreading and dragging is clearly larger wins.
        guard let pinch = pinchGesture, let scroll = scrollGesture, pinch.numberOfTouches >= 2 else {
            return super.gestureRecognizerShouldBegin(g)
        }
        let spread = abs(pinch.scale - 1) * 150
        let t = scroll.translation(in: self)
        if g === scroll { return spread < 12 || spread < hypot(t.x, t.y) / 2 }
        if g === pinch { return spread > hypot(t.x, t.y) / 2 }
        return super.gestureRecognizerShouldBegin(g)
    }

    /// The picture point under a touch. Callers move the Mac's pointer there.
    private func normalized(_ p: CGPoint) -> (Double, Double) {
        zoom.video = renderer.videoSize
        let n = zoom.point(at: p)
        pointer = n
        endEcho()             // the finger, Pencil or system pointer shows the place
        return (Double(n.x), Double(n.y))
    }

    /// Converts view points to Mac points for relative motion.
    private var trackpadGain: Double {
        let r = videoRect
        guard renderer.videoSize.width > 0 else { return 1.5 }
        // Mac points ≈ pixels / 2 on Retina; scale so a swipe across the phone
        // covers roughly the whole Mac screen width.
        let macPoints = renderer.videoSize.width / 2
        return max(1.0, Double(macPoints / r.width)) * 1.2
    }

    // MARK: Gestures

    private func setUpGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        tap.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber,
                                 UITouch.TouchType.pencil.rawValue as NSNumber,
                                 UITouch.TouchType.indirectPointer.rawValue as NSNumber]
        tap.delegate = self
        addGestureRecognizer(tap)

        let secondaryClick = UITapGestureRecognizer(target: self, action: #selector(onSecondaryClick(_:)))
        secondaryClick.buttonMaskRequired = .secondary
        // The button mask doesn't apply to fingers, so without this it can take plain taps.
        secondaryClick.allowedTouchTypes = [UITouch.TouchType.indirectPointer.rawValue as NSNumber]
        addGestureRecognizer(secondaryClick)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap(_:)))
        twoFingerTap.delegate = self
        twoFingerTap.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerTap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        longPress.minimumPressDuration = 0.5
        longPress.delegate = self
        addGestureRecognizer(longPress)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        addGestureRecognizer(pan)

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        scroll.delegate = self
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.allowedScrollTypesMask = .all          // trackpad / mouse wheel too
        addGestureRecognizer(scroll)
        scrollGesture = scroll

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        addGestureRecognizer(pinch)
        pinchGesture = pinch

        let movePicture = UIPanGestureRecognizer(target: self, action: #selector(onMovePicture(_:)))
        movePicture.delegate = self
        movePicture.minimumNumberOfTouches = 3
        movePicture.maximumNumberOfTouches = 3
        addGestureRecognizer(movePicture)

        let pencil = UIPencilInteraction()
        pencil.delegate = self
        addInteraction(pencil)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        addGestureRecognizer(hover)

        let watcher = TouchWatcher(target: nil, action: nil)
        watcher.onTouch = { [weak self] p in
            guard let comet = self?.comet else { return }
            if let p { comet.follow(p) } else { comet.stop() }
        }
        watcher.onFiveLanded = { [weak self] in
            guard let self else { return }
            // Other gestures may already have zoomed or moved the picture with the first fingers.
            fiveStart = pinchStart ?? zoom
        }
        watcher.onFiveSpread = { [weak self] in self?.playZero() }
        addGestureRecognizer(watcher)
        touchWatcher = watcher
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        // Pencil and trackpad/mouse taps are absolute in both modes.
        if activeMode == .direct || lastTouchType == .pencil || lastTouchType == .indirectPointer {
            let (x, y) = normalized(p)
            onEvent?(.pointerMove(x: x, y: y))
        }
        click(.left, at: p)
        lastTapTime = CACurrentMediaTime()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        lastTouchType = touch.type
        // The first finger decides, so a gesture keeps its meaning if it slides off the pad.
        if g.numberOfTouches == 0, !dragging {
            pointing = touch.type != .direct
            startedOnPad = touch.type == .direct && trackpad.map(TrackpadLayout.pad)?.contains(touch.location(in: self)) == true
        }
        return true
    }

    @objc private func onSecondaryClick(_ g: UITapGestureRecognizer) {
        let (x, y) = normalized(g.location(in: self))
        onEvent?(.pointerMove(x: x, y: y))
        click(.right, at: g.location(in: self))
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        if activeMode == .direct {
            let (x, y) = normalized(g.location(in: self))
            onEvent?(.pointerMove(x: x, y: y))
        }
        click(.right, at: g.location(in: self))
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        guard activeMode == .direct, g.state == .began else { return }
        let (x, y) = normalized(g.location(in: self))
        onEvent?(.pointerMove(x: x, y: y))
        click(.right, at: g.location(in: self))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// For on-screen buttons: clicks where the Mac's pointer is.
    func buttonClick(_ button: MouseButton, count: Int = 1) {
        for n in 1...max(1, count) {
            onEvent?(.button(button, down: true, clickCount: n))
            onEvent?(.button(button, down: false, clickCount: n))
        }
        lastClickTime = 0
        UISelectionFeedbackGenerator().selectionChanged()
    }

    /// For on-screen buttons that can be held while another finger moves the pointer.
    func holdButton(_ button: MouseButton, down: Bool) {
        if down { holding.insert(button) } else { holding.remove(button) }
        if down {
            let now = CACurrentMediaTime()
            let again = now - lastClickTime < 0.45 && lastHeld == button
            clickCount = again ? min(clickCount + 1, 3) : 1
            lastClickTime = now
            lastHeld = button
            UISelectionFeedbackGenerator().selectionChanged()
        }
        onEvent?(.button(button, down: down, clickCount: clickCount))
    }
    private var lastHeld: MouseButton?

    private func click(_ button: MouseButton, at p: CGPoint) {
        let now = CACurrentMediaTime()
        if now - lastClickTime < 0.45, hypot(p.x - lastClickPoint.x, p.y - lastClickPoint.y) < 30 {
            clickCount = min(clickCount + 1, 3)
        } else {
            clickCount = 1
        }
        lastHeld = nil
        lastClickTime = now
        lastClickPoint = p
        onEvent?(.button(button, down: true, clickCount: clickCount))
        onEvent?(.button(button, down: false, clickCount: clickCount))
        if activeMode == .trackpad { UISelectionFeedbackGenerator().selectionChanged() }
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: self)
        switch activeMode {
        case .direct:
            let (x, y) = normalized(p)
            switch g.state {
            case .began:
                // Start the drag where the finger first touched.
                let start = CGPoint(x: p.x - g.translation(in: self).x, y: p.y - g.translation(in: self).y)
                let (sx, sy) = normalized(start)
                onEvent?(.pointerMove(x: sx, y: sy))
                beginDrag()
                onEvent?(.pointerMove(x: x, y: y))
            case .changed:
                onEvent?(.pointerMove(x: x, y: y))
            default:
                onEvent?(.pointerMove(x: x, y: y))
                endDrag()
            }
        case .trackpad:
            let t = g.translation(in: self)
            switch g.state {
            case .began:
                lastPan = .zero
                // Tap, then drag within 0.35 s = click-and-drag (like a Mac trackpad).
                tapThenDrag = CACurrentMediaTime() - lastTapTime < 0.35
                if tapThenDrag { beginDrag() }
                // Small steps are fine while the picture keeps up. When it doesn't, the pointer has to be ours to draw,
                // so from then on it is placed, starting in the middle. Never in the middle of a drag.
                slow = PointerEcho.wanted(lag: lag(), before: slow)
                placing = pointer != nil || (slow && !dragging && holding.isEmpty)
                fallthrough
            case .changed:
                let d = CGPoint(x: t.x - lastPan.x, y: t.y - lastPan.y)
                lastPan = t
                if zoom.isZoomed || placing {
                    placePointer(movedBy: d)
                } else {
                    let gain = trackpadGain
                    onEvent?(.pointerDelta(dx: Double(d.x) * gain, dy: Double(d.y) * gain))
                }
            default:
                endDrag()
                tapThenDrag = false
            }
        }
    }

    private func placePointer(movedBy d: CGPoint) {
        let r = videoRect
        guard r.width > 0, r.height > 0 else { return }
        let seen = zoom.visible
        let from = pointer ?? zoom.point(at: CGPoint(x: seen.midX, y: seen.midY))
        // 1.2 points on this screen per point of finger travel, at any zoom.
        movePointer(to: CGPoint(x: min(max(from.x + d.x * 1.2 / r.width, 0), 1),
                                y: min(max(from.y + d.y * 1.2 / r.height, 0), 1)))
        if let pointer { zoom.reveal(pointer) }
        placePicture()
    }

    private func beginDrag() {
        dragging = true
        onEvent?(.button(.left, down: true, clickCount: 1))
    }

    private func endDrag() {
        guard dragging else { return }
        dragging = false
        onEvent?(.button(.left, down: false, clickCount: 1))
    }

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            lastScroll = .zero
            if activeMode == .direct {
                let (x, y) = normalized(g.location(in: self))
                onEvent?(.pointerMove(x: x, y: y))
            }
            onEvent?(.scroll(dx: 0, dy: 0, phase: .began))
        case .changed:
            let d = CGPoint(x: t.x - lastScroll.x, y: t.y - lastScroll.y)
            lastScroll = t
            onEvent?(.scroll(dx: Double(d.x), dy: Double(d.y), phase: .changed))
        default:
            onEvent?(.scroll(dx: 0, dy: 0, phase: .ended))
        }
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let (x, y) = normalized(g.location(in: self))
        onEvent?(.pointerMove(x: x, y: y))
    }

    // MARK: Accessibility

    /// Actions from the session around this view (keyboard, trackpad, close). They follow the clicks and scrolling.
    var sessionActions: [UIAccessibilityCustomAction] = [] {
        didSet { setUpAccessibility() }
    }

    /// With VoiceOver on, gestures here still reach the Mac; the rotor has the clicks.
    /// Switch Control and Voice Control use the same actions, by name ("Tap Right Click").
    private func setUpAccessibility() {
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        accessibilityHint = String(localized: "Gestures here control the computer. Actions has clicks, scrolling, the keyboard and more.")
        func action(_ name: String, _ run: @escaping (InputSurfaceView) -> Void) -> UIAccessibilityCustomAction {
            UIAccessibilityCustomAction(name: name) { [weak self] _ in
                guard let self else { return false }
                run(self)
                return true
            }
        }
        accessibilityCustomActions = [
            action(String(localized: "Click")) { $0.buttonClick(.left) },
            action(String(localized: "Right Click")) { $0.buttonClick(.right) },
            action(String(localized: "Double Click")) { $0.buttonClick(.left, count: 2) },
            action(String(localized: "Scroll Up")) { $0.scrollStep(120) },
            action(String(localized: "Scroll Down")) { $0.scrollStep(-120) },
        ] + sessionActions
    }

    private func scrollStep(_ dy: Double) {
        onEvent?(.scroll(dx: 0, dy: 0, phase: .began))
        onEvent?(.scroll(dx: 0, dy: dy, phase: .changed))
        onEvent?(.scroll(dx: 0, dy: 0, phase: .ended))
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }

    /// We stay first responder all session (to receive hardware keys); an empty
    /// inputView hides the soft keyboard until the user asks for it.
    private let noKeyboard = UIView(frame: .zero)
    var softKeyboardVisible = false {
        didSet { reloadInputViews() }
    }
    override var inputView: UIView? { softKeyboardVisible ? nil : noKeyboard }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key {
                onEvent?(.key(hidUsage: UInt16(key.keyCode.rawValue), down: true))
                handled = true
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key {
                onEvent?(.key(hidUsage: UInt16(key.keyCode.rawValue), down: false))
                handled = true
            }
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    // Soft keyboard (UIKeyInput)
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var keyboardType: UIKeyboardType = .asciiCapable

    func insertText(_ text: String) {
        if text == "\n" {
            tapKey(KeyMap.HID.returnKey)
        } else if !heldModifiers.isEmpty, text.count == 1, let usage = Self.hidUsage(for: Character(text.lowercased())) {
            // A toolbar modifier is held (e.g. ⌘): send a real key so shortcuts work.
            tapKey(usage)
        } else {
            onEvent?(.text(text))
        }
    }

    func deleteBackward() {
        tapKey(KeyMap.HID.backspace)
    }

    func tapKey(_ usage: UInt16) {
        onEvent?(.key(hidUsage: usage, down: true))
        onEvent?(.key(hidUsage: usage, down: false))
    }

    /// Toolbar modifiers toggle: first tap holds, second tap releases.
    func toggleModifier(_ usage: UInt16) -> Bool {
        if heldModifiers.contains(usage) {
            heldModifiers.remove(usage)
            onEvent?(.key(hidUsage: usage, down: false))
            return false
        }
        heldModifiers.insert(usage)
        onEvent?(.key(hidUsage: usage, down: true))
        return true
    }

    func releaseModifiers() {
        for m in heldModifiers { onEvent?(.key(hidUsage: m, down: false)) }
        heldModifiers.removeAll()
    }

    static func hidUsage(for c: Character) -> UInt16? {
        if let a = c.asciiValue {
            if a >= 97 && a <= 122 { return UInt16(a - 97) + 0x04 }     // a–z
            if a >= 49 && a <= 57 { return UInt16(a - 49) + 0x1E }      // 1–9
            if a == 48 { return 0x27 }                                  // 0
        }
        switch c {
        case " ": return 0x2C
        case "-": return 0x2D
        case "=": return 0x2E
        case "[": return 0x2F
        case "]": return 0x30
        case "\\": return 0x31
        case ";": return 0x33
        case "'": return 0x34
        case "`": return 0x35
        case ",": return 0x36
        case ".": return 0x37
        case "/": return 0x38
        default: return nil
        }
    }
}

// Double-tapping or squeezing the Pencil right-clicks where it hovers, unless it is set to do nothing.
extension InputSurfaceView: UIPencilInteractionDelegate {
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        if #unavailable(iOS 17.5) { pencilClick(UIPencilInteraction.preferredTapAction) }
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        pencilClick(UIPencilInteraction.preferredTapAction, at: tap.hoverPose?.location)
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }
        pencilClick(UIPencilInteraction.preferredSqueezeAction, at: squeeze.hoverPose?.location)
    }

    private func pencilClick(_ preferred: UIPencilPreferredAction, at p: CGPoint? = nil) {
        guard preferred != .ignore, !dragging else { return }
        if let p {
            let (x, y) = normalized(p)
            onEvent?(.pointerMove(x: x, y: y))
        }
        buttonClick(.right)
    }
}
