// SPDX-License-Identifier: Apache-2.0
// The pointer in the picture arrives a round trip after the finger moved. On a slow connection this one is drawn
// here at once, where the computer's pointer is going to be, and goes away when the picture has caught up.

import QuartzCore
import UIKit

final class PointerEcho {
    /// Round trips (ms) from which the picture's own pointer feels late, and below which it doesn't again.
    static let late = 60, prompt = 35

    static func wanted(lag: Int?, before: Bool) -> Bool {
        guard let lag else { return false }
        return lag >= (before ? prompt : late)
    }

    /// How long it stays after the last move: until the picture shows that move too.
    static func linger(lag: Int?) -> TimeInterval {
        min(max(Double(lag ?? 0) / 1000 * 2 + 0.3, 0.5), 3)
    }

    let layer = CAShapeLayer()
    private var hiding: DispatchWorkItem?
    private(set) var isShown = false

    init() {
        let p = UIBezierPath()
        let points: [(CGFloat, CGFloat)] = [(0, 0), (0, 16.5), (3.9, 13), (6.4, 18.8), (8.7, 17.8), (6.3, 12.2), (11.6, 12.2)]
        for (i, (x, y)) in points.enumerated() {
            let at = CGPoint(x: x * 1.25, y: y * 1.25)
            if i == 0 { p.move(to: at) } else { p.addLine(to: at) }
        }
        p.close()
        layer.path = p.cgPath
        layer.fillColor = UIColor.black.cgColor
        layer.strokeColor = UIColor.white.cgColor
        layer.lineWidth = 1.5
        layer.lineJoin = .round
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 2
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowPath = p.cgPath
        layer.opacity = 0
    }

    /// The tip, in the layer's superlayer. Follows zooming and moving the picture too.
    func place(_ tip: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = tip
        CATransaction.commit()
    }

    func show(for seconds: TimeInterval) {
        hiding?.cancel()
        if !isShown {
            isShown = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 1
            CATransaction.commit()
        }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func hide() {
        hiding?.cancel()
        hiding = nil
        guard isShown else { return }
        isShown = false
        layer.opacity = 0       // fades
    }
}
