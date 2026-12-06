// SPDX-License-Identifier: Apache-2.0
// Seeing less: text recognized on the Mac (no image leaves it), and only the part of the screen that changed.
// See docs/AI-NEXT.md, Part 1.

import CoreGraphics
import Foundation
import Vision

enum AIText {
    struct Line: Equatable, Sendable {
        var text: String
        /// Pixels of the image the text was read from, top-left origin.
        var frame: CGRect
    }

    /// The lines of text in an image, top to bottom, then left to right.
    static func recognize(_ image: CGImage) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let w = Double(image.width), h = Double(image.height)
        let lines = (request.results ?? []).compactMap { o -> Line? in
            guard let text = o.topCandidates(1).first?.string, !text.isEmpty else { return nil }
            let b = o.boundingBox   // normalized, bottom-left origin
            return Line(text: text, frame: CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h))
        }
        return order(lines)
    }

    /// Reading order: rows by their middle, a row being lines whose middles are within half a line of each other.
    static func order(_ lines: [Line]) -> [Line] {
        lines.sorted { a, b in
            let tolerance = min(a.frame.height, b.frame.height) / 2
            if abs(a.frame.midY - b.frame.midY) > tolerance { return a.frame.midY < b.frame.midY }
            return a.frame.minX < b.frame.minX
        }
    }
}

/// A screenshot's pixels, kept so the next one can say what changed.
struct AIFrame: Sendable {
    var shot: AIShot
    var width: Int
    var height: Int
    /// RGBA, 8 bits a channel, rows top to bottom.
    var pixels: [UInt8]

    init?(_ image: CGImage, shot: AIShot) {
        let w = image.width, h = image.height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.init(shot: shot, width: w, height: h, pixels: buffer)
    }

    init(shot: AIShot, width: Int, height: Int, pixels: [UInt8]) {
        self.shot = shot
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    static let tile = 16
    /// A channel has to move this much to count: below it is compression and font smoothing noise.
    static let threshold = 24

    /// The smallest rectangle, in pixels, holding every tile that changed. Nil when nothing did, or when the
    /// frames don't have the same size.
    func changed(since old: AIFrame) -> CGRect? {
        guard old.width == width, old.height == height, old.pixels.count == pixels.count else {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        let t = Self.tile
        pixels.withUnsafeBufferPointer { a in
            old.pixels.withUnsafeBufferPointer { b in
                for ty in stride(from: 0, to: height, by: t) {
                    for tx in stride(from: 0, to: width, by: t) {
                        if Self.tileDiffers(a, b, x: tx, y: ty, width: width, height: height) {
                            minX = min(minX, tx); minY = min(minY, ty)
                            maxX = max(maxX, min(tx + t, width)); maxY = max(maxY, min(ty + t, height))
                        }
                    }
                }
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func tileDiffers(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>,
                                    x: Int, y: Int, width: Int, height: Int) -> Bool {
        for row in y..<min(y + tile, height) {
            var i = (row * width + x) * 4
            let end = (row * width + min(x + tile, width)) * 4
            while i < end {
                if abs(Int(a[i]) - Int(b[i])) > threshold || abs(Int(a[i + 1]) - Int(b[i + 1])) > threshold
                    || abs(Int(a[i + 2]) - Int(b[i + 2])) > threshold { return true }
                i += 4
            }
        }
        return false
    }
}
