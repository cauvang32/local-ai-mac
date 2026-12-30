import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: make-icns.swift <output-png-path>\n", stderr)
    exit(2)
}

let outPath = CommandLine.arguments[1]
let size = 1024

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to allocate bitmap\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let fullRect = NSRect(x: 0, y: 0, width: size, height: size)
NSColor.clear.setFill()
fullRect.fill()

// Match Apple macOS HIG app icon proportions (~824x824 squircle centered in 1024x1024 canvas)
let inset: CGFloat = 100
let cardRect = fullRect.insetBy(dx: inset, dy: inset)
let squircle = NSBezierPath(roundedRect: cardRect, xRadius: 185, yRadius: 185)

NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor(white: 0.0, alpha: 0.24)
shadow.shadowOffset = NSSize(width: 0, height: -18)
shadow.shadowBlurRadius = 28
shadow.set()
NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1.0).setFill()
squircle.fill()
NSGraphicsContext.restoreGraphicsState()

let startColor = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1.0)
let endColor = NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)
if let gradient = NSGradient(starting: startColor, ending: endColor) {
    gradient.draw(in: squircle, angle: -45.0)
}

// Subtle inner top specular rim for macOS depth
NSGraphicsContext.saveGraphicsState()
squircle.addClip()
NSColor(white: 1.0, alpha: 0.22).setStroke()
let rim = NSBezierPath(roundedRect: cardRect.insetBy(dx: 3, dy: 3), xRadius: 182, yRadius: 182)
rim.lineWidth = 6
rim.stroke()
NSGraphicsContext.restoreGraphicsState()

// Minimal [ • ] emblem matching Local AI icon.svg
NSColor(white: 1.0, alpha: 0.96).setFill()
let scale = cardRect.width / 112.0
func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    let localX = (x - 8.0) * scale
    let localY = (y - 8.0) * scale
    return NSRect(
        x: cardRect.minX + localX,
        y: cardRect.maxY - (localY + h * scale),
        width: w * scale,
        height: h * scale
    )
}

// Left bracket '['
NSBezierPath(roundedRect: r(40, 44, 8, 40), xRadius: 12, yRadius: 12).fill()
NSBezierPath(roundedRect: r(40, 44, 20, 8), xRadius: 12, yRadius: 12).fill()
NSBezierPath(roundedRect: r(40, 76, 20, 8), xRadius: 12, yRadius: 12).fill()

// Right bracket ']'
NSBezierPath(roundedRect: r(80, 44, 8, 40), xRadius: 12, yRadius: 12).fill()
NSBezierPath(roundedRect: r(68, 44, 20, 8), xRadius: 12, yRadius: 12).fill()
NSBezierPath(roundedRect: r(68, 76, 20, 8), xRadius: 12, yRadius: 12).fill()

// Center dot
NSBezierPath(ovalIn: r(55, 55, 18, 18)).fill()

NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}

try pngData.write(to: URL(fileURLWithPath: outPath))
