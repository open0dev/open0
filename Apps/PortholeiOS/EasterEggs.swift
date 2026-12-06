// SPDX-License-Identifier: Apache-2.0
// Small surprises in a screen session. Each one only changes what this device draws: none sends anything to the
// Mac or changes what the session does, and none shows in the Mac's own picture. Hints are in Settings › About.
//
//  Five-finger pinch out   the picture folds into a 0 and opens again ("Open0").
//  Three-finger swipes     up, up, down, down, left, right: your finger leaves a comet trail for this session.

import PortholeCore
import UIKit

enum Surprises {
    /// Settings › About. On unless the person turned it off.
    static let key = "surprises"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

// MARK: - The swipe code

/// Three-finger swipes in order. Pure, so it can be tested without touches.
struct SwipeCode {
    enum Direction: Equatable { case up, down, left, right }

    static let sequence: [Direction] = [.up, .up, .down, .down, .left, .right]
    /// The whole code must fit in this many seconds.
    static let window: TimeInterval = 8
    /// Shorter moves are taps or wobbles, not swipes.
    static let minimumLength: CGFloat = 40

    private var entered: [(Direction, TimeInterval)] = []

    /// The direction of a swipe that moved by `t`, or nil when it was too short or too diagonal to tell.
    static func direction(of t: CGPoint) -> Direction? {
        let ax = abs(t.x), ay = abs(t.y)
        guard max(ax, ay) >= minimumLength, max(ax, ay) > min(ax, ay) * 1.5 else { return nil }
        return ax > ay ? (t.x > 0 ? .right : .left) : (t.y > 0 ? .down : .up)
    }

    /// True when this swipe completes the code. A wrong swipe starts over, counting itself as a first try.
    mutating func add(_ d: Direction, at time: TimeInterval) -> Bool {
        entered.removeAll { time - $0.1 > Self.window }
        entered.append((d, time))
        if entered.count > Self.sequence.count { entered.removeFirst(entered.count - Self.sequence.count) }
        // Keep the longest tail that is still the start of the code.
        while !entered.isEmpty, !Self.sequence.starts(with: entered.map(\.0)) { entered.removeFirst() }
        guard entered.count == Self.sequence.count else { return false }
        entered.removeAll()
        return true
    }
}

// MARK: - Comet trail

/// Sparks that follow a finger. Drawn here only; the Mac never sees them.
final class CometTrail {
    let layer = CAEmitterLayer()

    init(color: UIColor) {
        layer.emitterShape = .point
        layer.renderMode = .additive
        layer.birthRate = 0
        let spark = CAEmitterCell()
        spark.contents = Self.dot.cgImage
        spark.birthRate = 160
        spark.lifetime = 0.7
        spark.velocity = 30
        spark.velocityRange = 25
        spark.emissionRange = .pi * 2
        spark.scale = 0.5
        spark.scaleRange = 0.3
        spark.scaleSpeed = -0.6
        spark.alphaSpeed = -1.4
        spark.color = color.cgColor
        layer.emitterCells = [spark]
    }

    func follow(_ p: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.emitterPosition = p
        CATransaction.commit()
        layer.birthRate = 1
    }

    func stop() { layer.birthRate = 0 }

    private static let dot: UIImage = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { c in
        let colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
        let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
        c.cgContext.drawRadialGradient(g, startCenter: CGPoint(x: 8, y: 8), startRadius: 0,
                                       endCenter: CGPoint(x: 8, y: 8), endRadius: 8, options: [])
    }
}

/// Watches touches without taking part: it never wins, and no other gesture can stop it.
final class TouchWatcher: UIGestureRecognizer {
    var onTouch: ((CGPoint?) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { report(touches) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { report(touches) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }

    private func report(_ touches: Set<UITouch>) {
        guard let t = touches.first(where: { $0.type == .direct }), let view else { return }
        onTouch?(t.location(in: view))
    }

    private func finish(_ event: UIEvent) {
        let still = event.allTouches?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
        guard !still else { return }
        onTouch?(nil)
        state = .failed     // resets for the next touch
    }
}

// MARK: - The 0

enum ZeroEffect {
    /// Folds `layer` into an oval, a 0, ringed in the accent color, then opens it again. About 1.6 s.
    static func play(on layer: CALayer, tint: UIColor) {
        let w = layer.bounds.width, h = layer.bounds.height
        guard w > 1, h > 1 else { return }
        let small: CGFloat = 0.22
        let times: [NSNumber] = [0, 0.35, 0.65, 1]
        let ease = [CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .linear),
                    CAMediaTimingFunction(name: .easeOut)]

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [1, small, small * 1.08, 1]
        let corner = CAKeyframeAnimation(keyPath: "cornerRadius")
        corner.values = [0, min(w, h) / 2, min(w, h) / 2, 0]
        let border = CAKeyframeAnimation(keyPath: "borderWidth")
        border.values = [0, 6 / small, 6 / small, 0]
        let group = CAAnimationGroup()
        group.animations = [scale, corner, border]
        for a in group.animations! { (a as! CAKeyframeAnimation).keyTimes = times; (a as! CAKeyframeAnimation).timingFunctions = ease }
        group.duration = 1.6

        layer.borderColor = tint.cgColor
        layer.masksToBounds = true
        layer.add(group, forKey: "open0.zero")
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
    }
}
