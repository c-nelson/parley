// Parley's app icon: the menu-bar mark (Sources/Parley/BrandIcon.swift) drawn
// with CoreGraphics on a macOS-style rounded square, plus the .iconset that
// `iconutil` turns into Resources/AppIcon.icns.
//
//   swift scripts/make-icon.swift <outdir>
//
// Writes <outdir>/AppIcon.iconset/ (10 PNGs), <outdir>/AppIcon.icns (when
// iconutil is available), and two previews to look at: icon-512.png and
// menubar-4x.png (the three glyph states at 4x, on light and dark).
//
// The `Glyph` numbers mirror BrandIcon.Mark by hand: a script cannot import
// the app target. Change both files together.

import AppKit
import CoreGraphics
import Foundation

// MARK: - The mark, on the same 18 pt grid as BrandIcon.Mark

enum Glyph {
    static let canvas: CGFloat = 18
    static let strokeWidth: CGFloat = 1.5

    static func flipped(_ top: CGFloat, _ height: CGFloat) -> CGFloat {
        canvas - top - height
    }

    static let backBox = CGRect(x: 1.5, y: flipped(7.5, 7), width: 8, height: 7)
    static let backRadius: CGFloat = 2.4
    static let backTailBase: ClosedRange<CGFloat> = 3.9...6.2
    static let backTailApex = CGPoint(x: 2.4, y: 1.7)

    static let frontBox = CGRect(x: 5, y: flipped(2, 9), width: 11.5, height: 9)
    static let frontRadius: CGFloat = 2.9
    static let frontTailBase: ClosedRange<CGFloat> = 11.0...13.4
    static let frontTailApex = CGPoint(x: 14.9, y: 5.4)

    static let barCenters: [CGFloat] = [6.85, 9.45, 12.05, 14.65]
    static let barHeights: [CGFloat] = [3.0, 5.5, 2.5, 4.0]
    static let barWidth: CGFloat = 1.5
    static var barCenterY: CGFloat { frontBox.midY }

    /// Both bubbles with their tails and the stroke's outer half, so the mark
    /// can be centred on its ink.
    static var bounds: CGRect {
        let half = strokeWidth / 2
        var box = frontBox.insetBy(dx: -half, dy: -half)
        box = box.union(backBox.insetBy(dx: -half, dy: -half))
        for apex in [backTailApex, frontTailApex] {
            box = box.union(
                CGRect(
                    x: apex.x - half, y: apex.y - half,
                    width: strokeWidth, height: strokeWidth
                )
            )
        }
        return box
    }

    static var backPath: CGPath {
        bubble(backBox, radius: backRadius, tailBase: backTailBase, tailApex: backTailApex)
    }

    static var frontPath: CGPath {
        bubble(frontBox, radius: frontRadius, tailBase: frontTailBase, tailApex: frontTailApex)
    }

    static var barPaths: [CGPath] {
        zip(barCenters, barHeights).map { pill(centerX: $0, height: $1) }
    }

    static var dotPaths: [CGPath] {
        barCenters.map { pill(centerX: $0, height: barWidth) }
    }

    static func pill(centerX: CGFloat, height: CGFloat) -> CGPath {
        let rect = CGRect(
            x: centerX - barWidth / 2, y: barCenterY - height / 2,
            width: barWidth, height: max(height, barWidth)
        )
        return CGPath(
            roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2,
            transform: nil
        )
    }

    /// Clockwise rounded rectangle whose bottom edge detours through the tail
    /// apex: one contour, so it strokes cleanly and fills as one shape.
    static func bubble(
        _ box: CGRect, radius r: CGFloat,
        tailBase: ClosedRange<CGFloat>, tailApex apex: CGPoint
    ) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: box.minX + r, y: box.maxY))
        path.addLine(to: CGPoint(x: box.maxX - r, y: box.maxY))
        path.addArc(
            center: CGPoint(x: box.maxX - r, y: box.maxY - r), radius: r,
            startAngle: .pi / 2, endAngle: 0, clockwise: true
        )
        path.addLine(to: CGPoint(x: box.maxX, y: box.minY + r))
        path.addArc(
            center: CGPoint(x: box.maxX - r, y: box.minY + r), radius: r,
            startAngle: 0, endAngle: -.pi / 2, clockwise: true
        )
        path.addLine(to: CGPoint(x: tailBase.upperBound, y: box.minY))
        path.addLine(to: apex)
        path.addLine(to: CGPoint(x: tailBase.lowerBound, y: box.minY))
        path.addLine(to: CGPoint(x: box.minX + r, y: box.minY))
        path.addArc(
            center: CGPoint(x: box.minX + r, y: box.minY + r), radius: r,
            startAngle: -.pi / 2, endAngle: .pi, clockwise: true
        )
        path.addLine(to: CGPoint(x: box.minX, y: box.maxY - r))
        path.addArc(
            center: CGPoint(x: box.minX + r, y: box.maxY - r), radius: r,
            startAngle: .pi, endAngle: .pi / 2, clockwise: true
        )
        path.closeSubpath()
        return path
    }
}

// MARK: - Drawing the mark

enum GlyphState: String, CaseIterable {
    case idle, recording, busy
}

/// Draws one glyph into `ctx`, in canvas units, with the box's bottom-left at
/// `origin`. `scale` is pixels per canvas unit.
func drawGlyph(
    _ ctx: CGContext, state: GlyphState, color: CGColor,
    origin: CGPoint, scale: CGFloat
) {
    ctx.saveGState()
    ctx.translateBy(x: origin.x, y: origin.y)
    ctx.scaleBy(x: scale, y: scale)

    // The back bubble stops at the front bubble's edge (SF Symbols does the
    // same): two crossing outlines are illegible at 16 pt.
    let outside = CGMutablePath()
    outside.addRect(CGRect(x: -40, y: -40, width: 200, height: 200))
    outside.addPath(Glyph.frontPath)
    ctx.saveGState()
    ctx.addPath(outside)
    ctx.clip(using: .evenOdd)
    ctx.addPath(Glyph.backPath)
    ctx.setLineWidth(Glyph.strokeWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(color)
    ctx.strokePath()
    ctx.restoreGState()

    switch state {
    case .recording:
        // Solid bubble, waveform punched through to whatever is behind it.
        let solid = CGMutablePath()
        solid.addPath(Glyph.frontPath)
        for bar in Glyph.barPaths { solid.addPath(bar) }
        ctx.addPath(solid)
        ctx.setFillColor(color)
        ctx.fillPath(using: .evenOdd)
    case .idle, .busy:
        ctx.addPath(Glyph.frontPath)
        ctx.setLineWidth(Glyph.strokeWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(color)
        ctx.strokePath()
        ctx.setFillColor(color)
        for bar in (state == .busy ? Glyph.dotPaths : Glyph.barPaths) {
            ctx.addPath(bar)
            ctx.fillPath()
        }
    }
    ctx.restoreGState()
}

// MARK: - The app icon

enum Palette {
    static let indigo: UInt32 = 0x3A2779
    static let blue: UInt32 = 0x1F4189
    static let teal: UInt32 = 0x118C86

    static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static func gradient(_ stops: [(CGFloat, UInt32, CGFloat)]) -> CGGradient {
        let colors = stops.map { color($0.1, alpha: $0.2) } as CFArray
        return CGGradient(
            colorsSpace: sRGB, colors: colors, locations: stops.map { $0.0 }
        )!
    }

    static let background = gradient([(0, indigo, 1), (0.52, blue, 1), (1, teal, 1)])
    static let topLight = gradient([(0, 0xFFFFFF, 0.16), (1, 0xFFFFFF, 0)])
    static let bottomShade = gradient([(0, 0x000000, 0.14), (1, 0x000000, 0)])
    static let rim = gradient([(0, 0xFFFFFF, 0.34), (0.6, 0xFFFFFF, 0.10), (1, 0xFFFFFF, 0.05)])
    static let mark = gradient([(0, 0xFFFFFF, 1), (1, 0xCBD9F2, 1)])
}

/// macOS 11+ icon grid: a rounded square inside a 1024 canvas with a 100 px
/// margin for its shadow, drawn here as a superellipse ("squircle") rather
/// than a plain rounded rectangle so the corners turn continuously.
func squircle(in rect: CGRect, exponent n: CGFloat = 5, samples: Int = 1600) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    for i in 0..<samples {
        let t = 2 * CGFloat.pi * CGFloat(i) / CGFloat(samples)
        let ct = cos(t), st = sin(t)
        let x = rect.midX + a * pow(abs(ct), 2 / n) * (ct < 0 ? -1 : 1)
        let y = rect.midY + b * pow(abs(st), 2 / n) * (st < 0 ? -1 : 1)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

/// One app-icon rendering, in design units (a 1024 pt canvas).
func drawIcon(_ ctx: CGContext) {
    let square = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(in: square)

    // Shadow first: an opaque fill under a shadow, then the gradient clipped
    // to the same outline, so the shadow is not doubled.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14), blur: 36,
        color: Palette.color(0x0B0A1F, alpha: 0.4)
    )
    ctx.addPath(shape)
    ctx.setFillColor(Palette.color(0x1B1640))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.drawLinearGradient(
        Palette.background,
        start: CGPoint(x: square.minX, y: square.maxY),
        end: CGPoint(x: square.maxX, y: square.minY), options: []
    )
    // Light pooling at the top, weight gathering at the bottom: enough depth
    // for the mark to sit on, none of it competing with the mark.
    ctx.drawLinearGradient(
        Palette.topLight,
        start: CGPoint(x: square.midX, y: square.maxY),
        end: CGPoint(x: square.midX, y: square.midY + 120), options: []
    )
    ctx.drawLinearGradient(
        Palette.bottomShade,
        start: CGPoint(x: square.midX, y: square.minY),
        end: CGPoint(x: square.midX, y: square.minY + 260), options: []
    )

    // Rim light: bright along the top edge, nearly gone at the bottom.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setLineWidth(4)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        Palette.rim,
        start: CGPoint(x: 0, y: square.maxY),
        end: CGPoint(x: 0, y: square.minY), options: []
    )
    ctx.restoreGState()
    ctx.restoreGState()

    // The mark: solid front bubble with the waveform punched through to the
    // gradient, sized to 58% of the square.
    let bounds = Glyph.bounds
    let scale = (square.width * 0.58) / bounds.width
    let origin = CGPoint(
        x: square.midX - bounds.midX * scale,
        y: square.midY - bounds.midY * scale
    )
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10), blur: 22,
        color: Palette.color(0x08122B, alpha: 0.32)
    )
    drawGlyph(ctx, state: .recording, color: Palette.color(0xFFFFFF), origin: origin, scale: scale)
    ctx.restoreGState()

    // A little vertical fall-off on the mark so the white is not dead flat.
    let markShape = CGMutablePath()
    markShape.addPath(Glyph.frontPath)
    for bar in Glyph.barPaths { markShape.addPath(bar) }
    ctx.saveGState()
    ctx.translateBy(x: origin.x, y: origin.y)
    ctx.scaleBy(x: scale, y: scale)
    ctx.addPath(markShape)
    ctx.clip(using: .evenOdd)
    ctx.drawLinearGradient(
        Palette.mark,
        start: CGPoint(x: 0, y: Glyph.canvas), end: CGPoint(x: 0, y: 0),
        options: []
    )
    ctx.restoreGState()
}

// MARK: - Rendering to PNG

func render(pixels: Int, _ draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard
        let ctx = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
            bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    else { fatalError("cannot create a \(pixels) px context") }
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    draw(ctx)
    guard let image = ctx.makeImage() else { fatalError("cannot rasterise") }
    return NSBitmapImageRep(cgImage: image)
}

func writePNG(_ rep: NSBitmapImageRep, to url: URL) {
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("cannot encode \(url.lastPathComponent)")
    }
    try! data.write(to: url)
}

/// The three glyph states at 4x, on light and dark rows: the sizes they are
/// actually seen at in the menu bar, next to the system's own icons.
func menuBarPreview() -> NSBitmapImageRep {
    let cell: CGFloat = 72  // 18 pt at 4x
    let gap: CGFloat = 12
    let pad: CGFloat = 10
    let columns = CGFloat(GlyphState.allCases.count)
    let width = Int(pad * 2 + cell * columns + gap * (columns - 1))
    let height = Int(pad * 2 + cell * 2 + gap)

    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)

    // Light row on top, dark row below — a template glyph has to work on both.
    for row in 0..<2 {
        let dark = row == 1
        let y = CGFloat(height) - pad - CGFloat(row + 1) * cell - CGFloat(row) * gap
        let band = CGRect(x: 0, y: y - gap / 2, width: CGFloat(width), height: cell + gap)
        ctx.setFillColor(Palette.color(dark ? 0x1E1E20 : 0xFAFAFA))
        ctx.fill(band)
        for (column, state) in GlyphState.allCases.enumerated() {
            let x = pad + CGFloat(column) * (cell + gap)
            drawGlyph(
                ctx, state: state,
                color: Palette.color(dark ? 0xF2F2F2 : 0x111111),
                origin: CGPoint(x: x, y: y), scale: 4
            )
        }
    }
    return NSBitmapImageRep(cgImage: ctx.makeImage()!)
}

// MARK: - Main

let arguments = CommandLine.arguments.dropFirst()
guard let outdir = arguments.first else {
    FileHandle.standardError.write(Data("usage: swift scripts/make-icon.swift <outdir>\n".utf8))
    exit(1)
}

let out = URL(fileURLWithPath: outdir, isDirectory: true)
let iconset = out.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, pixels) in sizes {
    let rep = render(pixels: pixels) { drawIcon($0) }
    writePNG(rep, to: iconset.appendingPathComponent("\(name).png"))
}

// Previews to look at before committing.
writePNG(render(pixels: 512) { drawIcon($0) }, to: out.appendingPathComponent("icon-512.png"))
writePNG(menuBarPreview(), to: out.appendingPathComponent("menubar-4x.png"))

// iconutil is part of macOS; if it is missing (or refuses), say so rather than
// leaving a half-made deliverable unexplained.
let icns = out.appendingPathComponent("AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
do {
    try iconutil.run()
    iconutil.waitUntilExit()
} catch {
    FileHandle.standardError.write(Data("iconutil not run: \(error)\n".utf8))
    exit(2)
}
guard iconutil.terminationStatus == 0, FileManager.default.fileExists(atPath: icns.path) else {
    FileHandle.standardError.write(Data("iconutil failed (\(iconutil.terminationStatus))\n".utf8))
    exit(2)
}
print("wrote \(icns.path) and previews in \(out.path)")
