import AppKit

/// Parley's mark: two overlapping speech bubbles, the front one carrying a
/// short waveform — talking with your agents by voice and hearing them answer.
/// Deliberately not a microphone: while Parley holds the mic the menu bar
/// already shows Apple's orange privacy dot and mic glyph, and a third mic
/// would be mistaken for either of them.
///
/// `Mark` holds the geometry on an 18 pt grid. scripts/make-icon.swift mirrors
/// those numbers by hand (a script cannot import an executable target's
/// internals), so change both files together.
enum BrandIcon {
    /// Template image for the status item: alpha only, so macOS tints it for
    /// light and dark menu bars.
    ///
    /// - `recording`: the front bubble goes solid and the waveform is punched
    ///   out of it — the heaviest of the three, so it reads first.
    /// - `busy`: the waveform collapses to an ellipsis: Parley has your words
    ///   and is waiting for the agent's.
    static func menuBar(recording: Bool, busy: Bool) -> NSImage {
        let image = NSImage(
            size: NSSize(width: Mark.canvas, height: Mark.canvas), flipped: false
        ) { _ in
            draw(recording: recording, busy: busy)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Parley"
        return image
    }

    static func draw(recording: Bool, busy: Bool) {
        // The back bubble stops where the front one covers it, the way
        // overlapping glyphs are drawn in SF Symbols. At 16 pt two crossing
        // outlines read as a smudge, so clip rather than let them tangle.
        NSGraphicsContext.saveGraphicsState()
        Mark.outsideFrontBubble.addClip()
        Mark.stroke(Mark.backBubble)
        NSGraphicsContext.restoreGraphicsState()

        if recording {
            // One even-odd fill: solid bubble with the waveform as holes, so
            // the menu bar shows through them.
            let solid = NSBezierPath()
            solid.append(Mark.frontBubble)
            for bar in Mark.bars { solid.append(bar) }
            solid.windingRule = .evenOdd
            NSColor.black.setFill()
            solid.fill()
        } else {
            Mark.stroke(Mark.frontBubble)
            NSColor.black.setFill()
            for bar in busy ? Mark.dots : Mark.bars { bar.fill() }
        }
    }
}

/// The mark's geometry, in AppKit's bottom-left origin on an 18 pt canvas.
/// The numbers are a designer's top-left grid flipped once by `flipped(_:_:)`,
/// not by hand.
enum Mark {
    static let canvas: CGFloat = 18

    /// 1.5 pt: the optical weight of Apple's own 18 pt status-item glyphs.
    static let strokeWidth: CGFloat = 1.5

    private static func flipped(_ top: CGFloat, _ height: CGFloat) -> CGFloat {
        canvas - top - height
    }

    /// Behind and down-left: hollow, with its own tail pointing down-left so
    /// both shapes read as speech bubbles, and the two tails point the same
    /// way, outward, which is what makes the pair read as a conversation.
    static let backBox = NSRect(x: 1.5, y: flipped(7.5, 7), width: 8, height: 7)
    static let backRadius: CGFloat = 2.4
    static let backTailBase: ClosedRange<CGFloat> = 3.9...6.2
    static let backTailApex = NSPoint(x: 2.4, y: 1.7)

    /// In front and up-right: the bubble that speaks, with the waveform.
    static let frontBox = NSRect(x: 5, y: flipped(2, 9), width: 11.5, height: 9)
    static let frontRadius: CGFloat = 2.9
    static let frontTailBase: ClosedRange<CGFloat> = 11.0...13.4
    static let frontTailApex = NSPoint(x: 14.9, y: 5.4)

    /// Four bars, 2.6 pt apart, centred on the speaking bubble's midline: an
    /// audio level with a real peak, not three equal pills that read as an
    /// ellipsis.
    static let barCenters: [CGFloat] = [6.85, 9.45, 12.05, 14.65]
    static let barHeights: [CGFloat] = [3.0, 5.5, 2.5, 4.0]
    static let barWidth: CGFloat = 1.5
    static var barCenterY: CGFloat { frontBox.midY }

    static var backBubble: NSBezierPath {
        bubble(backBox, radius: backRadius, tailBase: backTailBase, tailApex: backTailApex)
    }

    /// Front bubble with its tail as one closed, non-self-intersecting
    /// contour: it strokes as a clean outline and fills as a single shape.
    static var frontBubble: NSBezierPath {
        bubble(frontBox, radius: frontRadius, tailBase: frontTailBase, tailApex: frontTailApex)
    }

    /// Waveform: rounded bars whose width equals the stroke weight, so the
    /// punched-out version keeps the same rhythm as the drawn one.
    static var bars: [NSBezierPath] {
        zip(barCenters, barHeights).map {
            pill(centerX: $0, centerY: barCenterY, width: barWidth, height: $1)
        }
    }

    /// The busy variant: the same four columns, at rest.
    static var dots: [NSBezierPath] {
        barCenters.map {
            pill(centerX: $0, centerY: barCenterY, width: barWidth, height: barWidth)
        }
    }

    /// Everything outside the front bubble: the clip that keeps the back
    /// bubble's outline from reappearing underneath it.
    static var outsideFrontBubble: NSBezierPath {
        let path = NSBezierPath(
            rect: NSRect(x: -4, y: -4, width: canvas + 8, height: canvas + 8)
        )
        path.append(frontBubble)
        path.windingRule = .evenOdd
        return path
    }

    static func stroke(_ path: NSBezierPath) {
        path.lineWidth = strokeWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    private static func pill(
        centerX: CGFloat, centerY: CGFloat, width: CGFloat, height: CGFloat
    ) -> NSBezierPath {
        let rect = NSRect(
            x: centerX - width / 2, y: centerY - height / 2,
            width: width, height: max(height, width)
        )
        return NSBezierPath(roundedRect: rect, xRadius: width / 2, yRadius: width / 2)
    }

    /// Clockwise rounded rectangle whose bottom edge detours through a tail
    /// apex — one contour, no overlapping sub-shapes to double-fill or show
    /// seams when stroked.
    private static func bubble(
        _ box: NSRect, radius r: CGFloat,
        tailBase: ClosedRange<CGFloat>, tailApex apex: NSPoint
    ) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: box.minX + r, y: box.maxY))
        path.line(to: NSPoint(x: box.maxX - r, y: box.maxY))
        path.appendArc(
            withCenter: NSPoint(x: box.maxX - r, y: box.maxY - r), radius: r,
            startAngle: 90, endAngle: 0, clockwise: true
        )
        path.line(to: NSPoint(x: box.maxX, y: box.minY + r))
        path.appendArc(
            withCenter: NSPoint(x: box.maxX - r, y: box.minY + r), radius: r,
            startAngle: 0, endAngle: -90, clockwise: true
        )
        path.line(to: NSPoint(x: tailBase.upperBound, y: box.minY))
        path.line(to: apex)
        path.line(to: NSPoint(x: tailBase.lowerBound, y: box.minY))
        path.line(to: NSPoint(x: box.minX + r, y: box.minY))
        path.appendArc(
            withCenter: NSPoint(x: box.minX + r, y: box.minY + r), radius: r,
            startAngle: 270, endAngle: 180, clockwise: true
        )
        path.line(to: NSPoint(x: box.minX, y: box.maxY - r))
        path.appendArc(
            withCenter: NSPoint(x: box.minX + r, y: box.maxY - r), radius: r,
            startAngle: 180, endAngle: 90, clockwise: true
        )
        path.close()
        return path
    }
}
