import AppKit
import SwiftUI

/// The Postmark menu-bar glyph: an envelope inside `doc.text.viewfinder`-style
/// corner brackets, rasterized into explicit 1×/2×/3× bitmap template reps so
/// NSStatusBarButton always composites it with the menu bar's current vibrancy
/// (never dropping back to raw black strokes on dark menu bars).
enum MenuBarGlyph {
    private static let cachedImage: NSImage = renderImage(pointSize: 18)

    static func image(pointSize: CGFloat = 18) -> NSImage {
        if pointSize == 18 {
            return cachedImage
        }
        return renderImage(pointSize: pointSize)
    }

    private static func renderImage(pointSize: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize))
        for scale in [CGFloat(1), CGFloat(2), CGFloat(3)] {
            if let rep = rasterizedRep(pointSize: pointSize, scale: scale) {
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = true
        image.accessibilityDescription = "Postmark"
        return image
    }

    private static func rasterizedRep(pointSize: CGFloat, scale: CGFloat) -> NSBitmapImageRep? {
        let pixels = Int((pointSize * scale).rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: pointSize, height: pointSize)

        guard let baseContext = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        let cgContext = baseContext.cgContext
        cgContext.saveGState()
        cgContext.translateBy(x: 0, y: CGFloat(pixels))
        cgContext.scaleBy(x: scale, y: -scale)

        let flippedContext = NSGraphicsContext(cgContext: cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flippedContext
        drawGlyph(pointSize: pointSize)
        NSGraphicsContext.restoreGraphicsState()

        cgContext.restoreGState()
        return rep
    }

    private static func drawGlyph(pointSize: CGFloat) {
        // Crop to the glyph's bounds (stroke edge 199…825) and scale into the image.
        let origin: CGFloat = 200, span: CGFloat = 624
        let k = pointSize / span
        let transform = NSAffineTransform()
        transform.scale(by: k)
        transform.translateX(by: -origin, yBy: -origin)
        transform.concat()

        let path = NSBezierPath()
        path.lineWidth = 46
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        // Viewfinder corner brackets.
        appendBracket(to: path, from: (222, 372), corner: (222, 222), to: (372, 222))
        appendBracket(to: path, from: (652, 222), corner: (802, 222), to: (802, 372))
        appendBracket(to: path, from: (802, 652), corner: (802, 802), to: (652, 802))
        appendBracket(to: path, from: (372, 802), corner: (222, 802), to: (222, 652))

        // Envelope body and flap.
        path.append(NSBezierPath(roundedRect: NSRect(x: 330, y: 390, width: 364, height: 244), xRadius: 39, yRadius: 39))
        path.move(to: NSPoint(x: 355.5, y: 414.4))
        path.line(to: NSPoint(x: 512, y: 531.5))
        path.line(to: NSPoint(x: 668.5, y: 414.4))

        NSColor.black.setStroke()
        path.stroke()
    }

    /// A straight arm into a 70-unit rounded corner and out along the other arm.
    private static func appendBracket(
        to path: NSBezierPath,
        from a: (CGFloat, CGFloat),
        corner c: (CGFloat, CGFloat),
        to b: (CGFloat, CGFloat)
    ) {
        let r: CGFloat = 70
        func toward(_ p: (CGFloat, CGFloat), _ q: (CGFloat, CGFloat), _ d: CGFloat) -> NSPoint {
            let dx = q.0 - p.0, dy = q.1 - p.1
            let len = (dx * dx + dy * dy).squareRoot()
            return NSPoint(x: p.0 + dx / len * d, y: p.1 + dy / len * d)
        }
        let start = toward(c, a, r), end = toward(c, b, r)
        let corner = NSPoint(x: c.0, y: c.1)
        path.move(to: NSPoint(x: a.0, y: a.1))
        path.line(to: start)
        // Quadratic corner (matches the SVG `Q`) expressed as a cubic.
        path.curve(
            to: end,
            controlPoint1: NSPoint(x: start.x + (corner.x - start.x) * 2 / 3, y: start.y + (corner.y - start.y) * 2 / 3),
            controlPoint2: NSPoint(x: end.x + (corner.x - end.x) * 2 / 3, y: end.y + (corner.y - end.y) * 2 / 3)
        )
        path.line(to: NSPoint(x: b.0, y: b.1))
    }
}

#if DEBUG
#Preview("Menu Bar Glyph") {
    VStack(spacing: 16) {
        HStack(spacing: 24) {
            VStack(spacing: 4) {
                Image(nsImage: MenuBarGlyph.image())
                    .renderingMode(.template)
                    .foregroundStyle(.white)
                Text("Active").font(.caption2).foregroundStyle(.white.opacity(0.7))
            }
            VStack(spacing: 4) {
                Image(nsImage: MenuBarGlyph.image())
                    .renderingMode(.template)
                    .foregroundStyle(.white.opacity(0.4))
                Text("Paused").font(.caption2).foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.85)))

        HStack(spacing: 24) {
            VStack(spacing: 4) {
                Image(nsImage: MenuBarGlyph.image())
                    .renderingMode(.template)
                    .foregroundStyle(.black)
                Text("Active").font(.caption2).foregroundStyle(.black.opacity(0.6))
            }
            VStack(spacing: 4) {
                Image(nsImage: MenuBarGlyph.image())
                    .renderingMode(.template)
                    .foregroundStyle(.black.opacity(0.35))
                Text("Paused").font(.caption2).foregroundStyle(.black.opacity(0.6))
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.92)))
    }
    .padding(20)
}
#endif
