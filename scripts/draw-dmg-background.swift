#!/usr/bin/env swift
// Usage, from the repository root: scripts/draw-dmg-background.swift
//
// Draws app/Resources/dmg-background.tiff, the picture in the window of the disk image, once
// for ordinary and once for Retina screens. Run it after changing this file, and commit the
// result. The colours are Palette's light ones: Finder shows the same picture in dark mode,
// and writes the icons' names in black on it.
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// In points, from the top left, as in Finder. scripts/lay-out-dmg.py puts the icons on the
// same line, 160 points from either side, and gives the window the size of the picture.
let size = CGSize(width: 640, height: 400)
let iconLine: CGFloat = 210
let arrow = (from: CGPoint(x: 268, y: iconLine), to: CGPoint(x: 372, y: iconLine))
let words = (text: "Drag Rolltop onto the Applications folder", size: CGFloat(22), baseline: CGFloat(82))

func color(_ rgb: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
}
let paper = color(0xFBF8F1), text = color(0x2C2823), ink = color(0x7A7061)

let fontFile = URL(filePath: "app/Sources/RolltopEditor/Resources/Fonts/SourceSerif4/SourceSerif4-Regular.otf")
guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(fontFile as CFURL) as? [CTFontDescriptor],
      let descriptor = descriptors.first
else { fatalError("Can't read \(fontFile.path). Run this from the repository root.") }
let font = CTFontCreateWithFontDescriptor(descriptor, words.size, nil)

func draw(scale: CGFloat) -> CGImage {
    let context = CGContext(
        data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(paper)
    context.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
    // From here on in points, from the top left.
    context.translateBy(x: 0, y: size.height * scale)
    context.scaleBy(x: scale, y: -scale)

    // Slightly curved, like a stroke of a pen.
    context.setStrokeColor(ink)
    context.setLineWidth(3)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    let middle = CGPoint(x: (arrow.from.x + arrow.to.x) / 2, y: arrow.from.y - 16)
    context.move(to: arrow.from)
    context.addQuadCurve(to: arrow.to, control: middle)
    context.strokePath()
    // The head points the way the curve ends.
    let angle = atan2(arrow.to.y - middle.y, arrow.to.x - middle.x)
    for side in [-1.0, 1.0] {
        let back = angle + .pi + side * 0.6
        context.move(to: CGPoint(x: arrow.to.x + 18 * cos(back), y: arrow.to.y + 18 * sin(back)))
        context.addLine(to: arrow.to)
    }
    context.strokePath()

    let line = CTLineCreateWithAttributedString(NSAttributedString(string: words.text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): text,
    ]))
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    context.textPosition = CGPoint(x: (size.width - width) / 2, y: words.baseline)
    CTLineDraw(line, context)
    return context.makeImage()!
}

let file = URL(filePath: "app/Resources/dmg-background.tiff")
let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString, 2, nil)!
for scale in [1.0, 2.0] {
    CGImageDestinationAddImage(destination, draw(scale: scale), [
        kCGImagePropertyDPIWidth: 72 * scale,
        kCGImagePropertyDPIHeight: 72 * scale,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5], // LZW
    ] as CFDictionary)
}
guard CGImageDestinationFinalize(destination) else { fatalError("Can't write \(file.path)") }
print("Drew \(file.path)")
