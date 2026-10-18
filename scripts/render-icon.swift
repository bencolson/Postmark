#!/usr/bin/env swift
/// Renders the Postmark app icon (an envelope inside `doc.text.viewfinder`-style
/// corner brackets, crossed by a scan line, on Apple Mail's blue gradient) into a
/// macOS `AppIcon.appiconset`, writing PNG slices + `Contents.json`. Xcode's
/// asset-catalog compiler consumes this set directly.
///
/// The design master is `scripts/icon/postmark-icon.svg`; this script draws the
/// same geometry with CoreGraphics (1024-unit, y-down space) so it builds
/// deterministically without an SVG renderer. Keep the two in sync. The menu-bar
/// glyph (`Postmark/App/MenuBarGlyph.swift`) is the same art minus the scan line.
///
///   make render-icon   ->   swift scripts/render-icon.swift
///
/// Idempotent: re-running overwrites slices with identical bytes.
import Foundation
import AppKit

let root: URL = {
    if CommandLine.arguments.count > 1 {
        return URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
}()

let setDir = root
    .appendingPathComponent("Postmark")
    .appendingPathComponent("Resources")
    .appendingPathComponent("Assets.xcassets")
    .appendingPathComponent("AppIcon.appiconset")
    .standardized

try FileManager.default.createDirectory(at: setDir, withIntermediateDirectories: true)

typealias Entry = (size: Int, scale: Int, filename: String)
let entries: [Entry] = [
    (16, 1, "app-icon-16x16@1x.png"), (16, 2, "app-icon-16x16@2x.png"), (16, 3, "app-icon-16x16@3x.png"),
    (32, 1, "app-icon-32x32@1x.png"), (32, 2, "app-icon-32x32@2x.png"), (32, 3, "app-icon-32x32@3x.png"),
    (128, 1, "app-icon-128x128@1x.png"), (128, 2, "app-icon-128x128@2x.png"), (128, 3, "app-icon-128x128@3x.png"),
    (256, 1, "app-icon-256x256@1x.png"), (256, 2, "app-icon-256x256@2x.png"), (256, 3, "app-icon-256x256@3x.png"),
    (512, 1, "app-icon-512x512@1x.png"), (512, 2, "app-icon-512x512@2x.png"), (512, 3, "app-icon-512x512@3x.png"),
]

let canvas: CGFloat = 1024
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: locations)!
}

// Palette sampled from Apple Mail's icon.
let background = gradient([rgb(0x7AC0F4), rgb(0x3A6CF7)], [0, 1])
let glyph = gradient([rgb(0xFFFFFF), rgb(0xFFFFFF), rgb(0xBCD7FF)], [0, 0.45, 1])
let sweep = gradient([rgb(0xFFFFFF, 0), rgb(0xFFFFFF, 0.32)], [0, 1])
let beam = rgb(0xFFD60A)

/// Viewfinder brackets + envelope outline, as a centreline path.
func glyphPath() -> CGPath {
    let p = CGMutablePath()
    let corners: [(CGPoint, CGPoint, CGPoint)] = [
        (CGPoint(x: 222, y: 372), CGPoint(x: 222, y: 222), CGPoint(x: 372, y: 222)),
        (CGPoint(x: 652, y: 222), CGPoint(x: 802, y: 222), CGPoint(x: 802, y: 372)),
        (CGPoint(x: 802, y: 652), CGPoint(x: 802, y: 802), CGPoint(x: 652, y: 802)),
        (CGPoint(x: 372, y: 802), CGPoint(x: 222, y: 802), CGPoint(x: 222, y: 652)),
    ]
    let r: CGFloat = 70
    for (a, c, b) in corners {
        func toward(_ q: CGPoint) -> CGPoint {
            let dx = q.x - c.x, dy = q.y - c.y
            let len = (dx * dx + dy * dy).squareRoot()
            return CGPoint(x: c.x + dx / len * r, y: c.y + dy / len * r)
        }
        p.move(to: a)
        p.addLine(to: toward(a))
        p.addQuadCurve(to: toward(b), control: c)
        p.addLine(to: b)
    }
    p.addRoundedRect(in: CGRect(x: 330, y: 390, width: 364, height: 244), cornerWidth: 39, cornerHeight: 39)
    p.move(to: CGPoint(x: 355.5, y: 414.4))
    p.addLine(to: CGPoint(x: 512, y: 531.5))
    p.addLine(to: CGPoint(x: 668.5, y: 414.4))
    return p
}

func vertical(_ g: CGGradient, _ y0: CGFloat, _ y1: CGFloat, in ctx: CGContext) {
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// Draws the full icon at `pixel` × `pixel`, scaling the 1024-unit design (never cropping).
func render(pixel: Int) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: pixel, height: pixel, bitsPerComponent: 8, bytesPerRow: 0,
                              space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let s = CGFloat(pixel) / canvas
    ctx.interpolationQuality = .high
    // Flip to the SVG's y-down space, then scale 1024 units onto the slice.
    ctx.translateBy(x: 0, y: CGFloat(pixel))
    ctx.scaleBy(x: s, y: -s)

    // Background tile on macOS's 824-unit icon grid, with the standard drop shadow.
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    // Shadow offsets are in device space (y-up), unaffected by the flip above.
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 20 * s, color: rgb(0x000000, 0.3))
    ctx.addPath(tile)
    ctx.setFillColor(rgb(0x3A6CF7))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    vertical(background, 100, 924, in: ctx)
    ctx.restoreGState()

    // Soft sweep above the scan line: the area already "read".
    ctx.saveGState()
    ctx.clip(to: CGRect(x: 300, y: 380, width: 424, height: 160))
    vertical(sweep, 380, 540, in: ctx)
    ctx.restoreGState()

    // Glyph strokes filled with the white → pale-blue gradient.
    ctx.saveGState()
    ctx.addPath(glyphPath().copy(strokingWithWidth: 46, lineCap: .round, lineJoin: .round, miterLimit: 10))
    ctx.clip()
    vertical(glyph, 260, 800, in: ctx)
    ctx.restoreGState()

    // Scan line.
    ctx.setStrokeColor(beam)
    ctx.setLineWidth(34)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: 276, y: 540))
    ctx.addLine(to: CGPoint(x: 748, y: 540))
    ctx.strokePath()

    return ctx.makeImage()
}

func pngData(pixel: Int) -> Data? {
    guard let cg = render(pixel: pixel) else { return nil }
    return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
}

struct ImageEntry: Codable {
    var idiom: String = "mac"
    let size: String
    let scale: String
    let filename: String

    enum CodingKeys: String, CodingKey {
        case idiom, size, scale, filename
    }
}

struct Manifest: Codable {
    let images: [ImageEntry]
    let info: Info
    struct Info: Codable { let author: String; let version: Int }
}

var contents: [ImageEntry] = []
for entry in entries {
    let pixel = entry.size * entry.scale
    guard let data = pngData(pixel: pixel) else {
        print("⚠️ failed to render \(entry.filename)")
        continue
    }
    try data.write(to: setDir.appendingPathComponent(entry.filename), options: .atomic)
    contents.append(ImageEntry(size: "\(entry.size)x\(entry.size)", scale: "\(entry.scale)x", filename: entry.filename))
}

let manifest = Manifest(images: contents, info: .init(author: "Postmark", version: 1))
let jsonData = try JSONEncoder().encode(manifest)
try jsonData.write(to: setDir.appendingPathComponent("Contents.json"), options: .atomic)

print("✅ Rendered \(contents.count) icon slices into \(setDir.path)")
