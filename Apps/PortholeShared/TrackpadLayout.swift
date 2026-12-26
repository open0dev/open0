// SPDX-License-Identifier: Apache-2.0
// Where the on-screen trackpad goes: docked under the picture on tall screens,
// in the bottom right corner on wide ones, or wherever the person dragged it (iPhone and iPad).

import CoreGraphics

enum TrackpadLayout {
    static let key = "showTrackpad"
    /// The person's own place and size, kept apart for tall and wide screens (see `Placement`).
    static let tallKey = "trackpadPlaceTall", wideKey = "trackpadPlaceWide"
    static let buttons: CGFloat = 48, margin: CGFloat = 12
    /// The strip on top that moves and resizes the panel (iPhone and iPad).
    static let handle: CGFloat = 32
    static let smallest = CGSize(width: 180, height: 170)

    static func docked(in size: CGSize) -> Bool { size.height > size.width }

    /// The whole panel, buttons included.
    static func panel(in size: CGSize, bottomInset: CGFloat = 0, trailingInset: CGFloat = 0) -> CGRect {
        let w: CGFloat, h: CGFloat
        if docked(in: size) {
            w = min(size.width - 2 * margin, 520)
            h = min(max(size.height * 0.36, 200), 360)
            return CGRect(x: (size.width - w) / 2, y: size.height - bottomInset - margin - h, width: w, height: h)
        }
        w = min(max(size.width * 0.36, 200), 360)
        h = min(max(size.height * 0.5, 160), 270)
        return CGRect(x: size.width - trailingInset - margin - w, y: size.height - bottomInset - margin - h, width: w, height: h)
    }

    /// The part that moves the pointer.
    static func pad(_ panel: CGRect) -> CGRect {
        CGRect(x: panel.minX, y: panel.minY + handle, width: panel.width, height: max(panel.height - handle - buttons, 0))
    }

    // MARK: Moving and resizing

    /// A panel the person placed. The position is a share of the free room, so a corner stays that corner when the
    /// screen changes size.
    struct Placement: Equatable {
        var x: CGFloat, y: CGFloat
        var size: CGSize

        init(_ panel: CGRect, in space: CGRect) {
            size = panel.size
            func share(_ at: CGFloat, _ free: CGFloat) -> CGFloat { free > 0 ? min(max(at / free, 0), 1) : 1 }
            x = share(panel.minX - space.minX, space.width - panel.width)
            y = share(panel.minY - space.minY, space.height - panel.height)
        }

        /// Nil for anything that isn't a stored placement (empty = never moved).
        init?(stored: String) {
            let n = stored.split(separator: ",").compactMap { Double($0) }
            guard n.count == 4, n.allSatisfy({ $0.isFinite && $0 >= 0 }), n[0] <= 1, n[1] <= 1 else { return nil }
            x = CGFloat(n[0])
            y = CGFloat(n[1])
            size = CGSize(width: n[2], height: n[3])
        }

        var stored: String { [x, y, size.width, size.height].map { "\(Double($0))" }.joined(separator: ",") }

        func panel(in space: CGRect) -> CGRect {
            let s = TrackpadLayout.fitted(size, in: space)
            return CGRect(x: space.minX + x * (space.width - s.width), y: space.minY + y * (space.height - s.height),
                          width: s.width, height: s.height)
        }
    }

    private static func fitted(_ s: CGSize, in space: CGRect) -> CGSize {
        CGSize(width: min(max(s.width, smallest.width), space.width), height: min(max(s.height, smallest.height), space.height))
    }

    static func moved(_ panel: CGRect, by t: CGSize, in space: CGRect) -> CGRect {
        let s = fitted(panel.size, in: space)
        return CGRect(x: min(max(panel.minX + t.width, space.minX), space.maxX - s.width),
                      y: min(max(panel.minY + t.height, space.minY), space.maxY - s.height), width: s.width, height: s.height)
    }

    /// Drags one of the top corners; the opposite bottom corner stays where it is.
    static func resized(_ panel: CGRect, by t: CGSize, leftCorner: Bool, in space: CGRect) -> CGRect {
        let bottom = min(panel.maxY, space.maxY)
        let h = min(max(panel.height - t.height, smallest.height), bottom - space.minY)
        if leftCorner {
            let right = min(panel.maxX, space.maxX)
            let w = min(max(panel.width - t.width, smallest.width), right - space.minX)
            return moved(CGRect(x: right - w, y: bottom - h, width: w, height: h), by: .zero, in: space)
        }
        let left = max(panel.minX, space.minX)
        let w = min(max(panel.width + t.width, smallest.width), space.maxX - left)
        return moved(CGRect(x: left, y: bottom - h, width: w, height: h), by: .zero, in: space)
    }

    /// Tall screens: the room above or below the panel, whichever is larger, for the picture. Nil when neither is
    /// worth it (or the screen is wide): the panel then floats over the picture.
    static func pictureSpace(beside panel: CGRect, in size: CGSize, top: CGFloat, bottom: CGFloat) -> CGRect? {
        guard docked(in: size) else { return nil }
        let above = CGRect(x: 0, y: top, width: size.width, height: max(panel.minY - 8 - top, 0))
        let belowTop = max(panel.maxY + 8, top)
        let below = CGRect(x: 0, y: belowTop, width: size.width, height: max(size.height - bottom - belowTop, 0))
        let best = above.height >= below.height ? above : below
        return best.height >= size.height * 0.33 ? best : nil
    }
}
