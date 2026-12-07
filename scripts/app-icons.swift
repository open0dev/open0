// SPDX-License-Identifier: Apache-2.0
// Makes the alternate app icons from the main one: swiftc -O scripts/app-icons.swift -o /tmp/app-icons && /tmp/app-icons
// Each is a hue shift of Apps/PortholeiOS/Assets.xcassets/AppIcon (the same glass, another color).

import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

let assets = URL(fileURLWithPath: "Apps/PortholeiOS/Assets.xcassets")
let src = assets.appendingPathComponent("AppIcon.appiconset/icon.png")
let input = CIImage(contentsOf: src)!
let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

func save(_ img: CIImage, _ name: String) {
    let cg = ctx.createCGImage(img, from: input.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
    // Opaque, no alpha: App Store icons can't have one.
    let w = cg.width, h = cg.height
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    let d = CGImageDestinationCreateWithURL(assets.appendingPathComponent("AppIcon-\(name).appiconset/icon.png") as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, c.makeImage()!, nil)
    CGImageDestinationFinalize(d)
}

func hue(_ deg: Double, sat: Double = 1, bright: Double = 0, ev: Double = 0) -> CIImage {
    let h = CIFilter.hueAdjust(); h.inputImage = input; h.angle = Float(deg * .pi / 180)
    let c = CIFilter.colorControls(); c.inputImage = h.outputImage; c.saturation = Float(sat); c.brightness = Float(bright); c.contrast = 1
    let e = CIFilter.exposureAdjust(); e.inputImage = c.outputImage; e.ev = Float(ev)
    return e.outputImage!
}

save(hue(64), "Blue")
save(hue(105), "Purple")
save(hue(170), "Pink")
save(hue(-125), "Orange")
save(hue(0, sat: 0.08), "Graphite")
let g = CIFilter.gammaAdjust(); g.inputImage = hue(60, sat: 0.35); g.power = 2.6
save(g.outputImage!, "Midnight")
