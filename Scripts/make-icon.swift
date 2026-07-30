#!/usr/bin/env swift

// Generates the app icon as a .iconset directory of PNGs, ready for `iconutil -c icns`.
//
// The mark is the "V" from the project logo: a downward-pointing rounded triangular ring
// with a translucent fold filling its centre. It is drawn as geometry rather than scaled
// from one master bitmap so every size stays crisp, and so the proportions can be adjusted
// at small sizes where a thin ring would turn to mush.
//
// Usage: swift Scripts/make-icon.swift <output.iconset directory>

import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.iconset>\n".utf8))
    exit(2)
}
let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

// MARK: - Palette

/// Sampled from the reference logo, then split into a gradient so the icon has some depth
/// in the Dock instead of reading as a flat rectangle.
let backgroundTop = CGColor(srgbRed: 0.33, green: 0.60, blue: 1.00, alpha: 1.0)     // #548FFF
let backgroundBottom = CGColor(srgbRed: 0.09, green: 0.35, blue: 0.89, alpha: 1.0)  // #1759E3

// MARK: - Geometry helpers

/// A closed polygon with rounded corners, built from tangent arcs.
func roundedPolygon(_ points: [CGPoint], radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    guard points.count >= 3 else { return path }

    func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    // Starting on an edge midpoint means the first arc has a well-defined incoming tangent.
    path.move(to: midpoint(points[0], points[1]))
    for index in 0..<points.count {
        let corner = points[(index + 1) % points.count]
        let following = points[(index + 2) % points.count]
        path.addArc(tangent1End: corner, tangent2End: following, radius: radius)
    }
    path.closeSubpath()
    return path
}

func scaled(_ points: [CGPoint], by factor: CGFloat) -> [CGPoint] {
    let centroid = CGPoint(
        x: points.reduce(0) { $0 + $1.x } / CGFloat(points.count),
        y: points.reduce(0) { $0 + $1.y } / CGFloat(points.count)
    )
    return points.map {
        CGPoint(
            x: centroid.x + ($0.x - centroid.x) * factor,
            y: centroid.y + ($0.y - centroid.y) * factor
        )
    }
}

func drawVerticalGradient(
    in context: CGContext,
    colors: [CGColor],
    locations: [CGFloat],
    fromY: CGFloat,
    toY: CGFloat,
    x: CGFloat
) {
    guard let gradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: colors as CFArray,
        locations: locations
    ) else { return }
    context.drawLinearGradient(
        gradient,
        start: CGPoint(x: x, y: fromY),
        end: CGPoint(x: x, y: toY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}

// MARK: - The icon

func makeIcon(pixels: Int) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    context.setAllowsAntialiasing(true)
    context.interpolationQuality = .high

    let size = CGFloat(pixels)
    // Flip to a top-left origin so the coordinates below read the way the design does.
    context.translateBy(x: 0, y: size)
    context.scaleBy(x: 1, y: -1)

    // Everything below is expressed against a 1024pt design canvas.
    let unit = size / 1024

    // --- rounded-square body -------------------------------------------------------
    // Apple's icon grid: a 824pt rounded square centred in a 1024pt canvas.
    let bodyInset = 100 * unit
    let body = CGRect(
        x: bodyInset,
        y: bodyInset,
        width: size - bodyInset * 2,
        height: size - bodyInset * 2
    )
    let bodyRadius = 185.4 * unit

    context.saveGState()
    context.addPath(CGPath(roundedRect: body, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil))
    context.clip()
    drawVerticalGradient(
        in: context,
        colors: [backgroundTop, backgroundBottom],
        locations: [0, 1],
        fromY: body.minY,
        toY: body.maxY,
        x: body.midX
    )
    context.restoreGState()

    // --- the "V" mark --------------------------------------------------------------
    let outerPoints = [
        CGPoint(x: 266 * unit, y: 312 * unit),
        CGPoint(x: 758 * unit, y: 312 * unit),
        CGPoint(x: 512 * unit, y: 750 * unit),
    ]

    // A thin ring disappears at 16pt, so the arms get thicker as the icon gets smaller.
    let innerScale: CGFloat
    switch pixels {
    case ..<32: innerScale = 0.30
    case ..<64: innerScale = 0.40
    default: innerScale = 0.50
    }
    let innerPoints = scaled(outerPoints, by: innerScale)

    let outerRadius = 62 * unit
    let innerRadius = max(2, 30 * unit * innerScale / 0.40)

    let outerPath = roundedPolygon(outerPoints, radius: outerRadius)
    let innerPath = roundedPolygon(innerPoints, radius: innerRadius)

    // The translucent fold, brightest along the top edge — the glassy detail from the logo.
    // Below 32pt there is not enough room for it to read as anything but noise.
    if pixels >= 32 {
        context.saveGState()
        context.addPath(innerPath)
        context.clip()
        drawVerticalGradient(
            in: context,
            colors: [
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.62),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06),
            ],
            locations: [0, 1],
            fromY: innerPoints[0].y,
            toY: innerPoints[2].y,
            x: outerPoints[2].x
        )
        context.restoreGState()
    }

    // The ring itself: outer triangle minus inner triangle, in one even-odd fill.
    context.saveGState()
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.addPath(outerPath)
    context.addPath(innerPath)
    context.fillPath(using: .evenOdd)
    context.restoreGState()

    return context.makeImage()
}

// MARK: - Write the iconset

/// The set `iconutil` expects. Several sizes are shared between a 1x and a @2x name.
let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16),
    ("icon_16x16@2x", 32),
    ("icon_32x32", 32),
    ("icon_32x32@2x", 64),
    ("icon_128x128", 128),
    ("icon_128x128@2x", 256),
    ("icon_256x256", 256),
    ("icon_256x256@2x", 512),
    ("icon_512x512", 512),
    ("icon_512x512@2x", 1024),
]

try? FileManager.default.removeItem(at: outputDirectory)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

var cache: [Int: Data] = [:]
for variant in variants {
    let data: Data
    if let existing = cache[variant.pixels] {
        data = existing
    } else {
        guard let image = makeIcon(pixels: variant.pixels) else {
            FileHandle.standardError.write(Data("could not render \(variant.pixels)px icon\n".utf8))
            exit(1)
        }
        let representation = NSBitmapImageRep(cgImage: image)
        representation.size = NSSize(width: variant.pixels, height: variant.pixels)
        guard let encoded = representation.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write(Data("could not encode \(variant.pixels)px icon\n".utf8))
            exit(1)
        }
        cache[variant.pixels] = encoded
        data = encoded
    }
    try data.write(to: outputDirectory.appendingPathComponent("\(variant.name).png"))
}

print("wrote \(variants.count) icon variants to \(outputDirectory.path)")
