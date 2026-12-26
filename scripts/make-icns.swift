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

let inset: CGFloat = 64
let cardRect = fullRect.insetBy(dx: inset, dy: inset)
let squircle = NSBezierPath(roundedRect: cardRect, xRadius: 210, yRadius: 210)

let startColor = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1.0)
let endColor = NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)
if let gradient = NSGradient(starting: startColor, ending: endColor) {
    gradient.draw(in: squircle, angle: -45.0)
}

// Minimal [ • ] emblem matching Local AI icon.svg
NSColor(white: 1.0, alpha: 0.95).setFill()
let scale = CGFloat(size) / 128.0
func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    // Flip Y from SVG top-left coordinates to Cocoa bottom-left coordinates
    return NSRect(x: x * scale, y: CGFloat(size) - (y + h) * scale, width: w * scale, height: h * scale)
}

// Left bracket '['
NSBezierPath(rect: r(40, 44, 8, 40)).fill()
NSBezierPath(rect: r(40, 44, 20, 8)).fill()
NSBezierPath(rect: r(40, 76, 20, 8)).fill()

// Right bracket ']'
NSBezierPath(rect: r(80, 44, 8, 40)).fill()
NSBezierPath(rect: r(68, 44, 20, 8)).fill()
NSBezierPath(rect: r(68, 76, 20, 8)).fill()

// Center dot
let dotRect = r(55, 55, 18, 18)
NSBezierPath(ovalIn: dotRect).fill()

NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}

try pngData.write(to: URL(fileURLWithPath: outPath))
