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
/// With Reduce Motion the sparks stay where they are born and fade, instead of flying off and shrinking.
final class CometTrail {
    let layer = CAEmitterLayer()

    init(color: UIColor, still: Bool = UIAccessibility.isReduceMotionEnabled) {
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
        if still {
            spark.birthRate = 60
            spark.velocity = 0
            spark.velocityRange = 0
            spark.scaleRange = 0
            spark.scaleSpeed = 0
        }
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

/// Five fingers spreading apart. Pure, so it can be tested without touches.
struct FiveSpread {
    static let fingers = 5
    /// How much wider the hand must open than when the fifth finger landed.
    static let growth: CGFloat = 1.4

    private var start: CGFloat?
    /// True once per touch sequence, after it fired.
    private(set) var fired = false

    /// The mean distance of the points from their middle.
    static func spread(of points: [CGPoint]) -> CGFloat {
        guard !points.isEmpty else { return 0 }
        let n = CGFloat(points.count)
        let mid = CGPoint(x: points.map(\.x).reduce(0, +) / n, y: points.map(\.y).reduce(0, +) / n)
        return points.map { hypot($0.x - mid.x, $0.y - mid.y) }.reduce(0, +) / n
    }

    enum Step: Equatable { case none, landed, fire }

    /// Feed the fingers that are down now. `.landed` when the fifth arrives, `.fire` once when they have spread.
    mutating func update(_ points: [CGPoint]) -> Step {
        guard points.count >= Self.fingers else { start = nil; return .none }
        let s = Self.spread(of: points)
        guard let start else { self.start = max(s, 1); return .landed }
        guard !fired, s >= start * Self.growth else { return .none }
        fired = true
        return .fire
    }

    /// Every finger is up: start again.
    mutating func reset() { start = nil; fired = false }
}

/// Watches touches without taking part: it never wins, and no other gesture can stop it. It sees every finger, so the
/// five-finger spread works whichever gesture took the touches first.
final class TouchWatcher: UIGestureRecognizer {
    var onTouch: ((CGPoint?) -> Void)?
    /// The fifth finger landed: remember the picture as it is.
    var onFiveLanded: (() -> Void)?
    /// Five fingers spread apart.
    var onFiveSpread: (() -> Void)?
    private(set) var five = FiveSpread()

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { report(touches, event) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { report(touches, event) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }

    private func down(_ event: UIEvent) -> [UITouch] {
        (event.allTouches ?? []).filter { $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled }
    }

    private func report(_ touches: Set<UITouch>, _ event: UIEvent) {
        guard let view else { return }
        if let t = touches.first(where: { $0.type == .direct }) { onTouch?(t.location(in: view)) }
        switch five.update(down(event).map { $0.location(in: view) }) {
        case .landed: onFiveLanded?()
        case .fire: onFiveSpread?()
        case .none: break
        }
    }

    private func finish(_ event: UIEvent) {
        guard down(event).isEmpty else { return }
        onTouch?(nil)
        five.reset()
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
