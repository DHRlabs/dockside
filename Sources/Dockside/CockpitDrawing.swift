import AppKit

/// Shared instrument drawing for the usage bubble and system strip.
enum CockpitDraw {
    /// A line with round caps whose cap ends stay inside `from`...`to`.
    static func roundTick(from: NSPoint, to: NSPoint, width: CGFloat, color: NSColor) {
        let length = hypot(to.x - from.x, to.y - from.y)
        guard length > 0, width > 0 else { return }
        let inset = min(width / 2, length / 2)
        let dx = (to.x - from.x) / length, dy = (to.y - from.y) / length
        let path = NSBezierPath()
        path.move(to: NSPoint(x: from.x + dx * inset, y: from.y + dy * inset))
        path.line(to: NSPoint(x: to.x - dx * inset, y: to.y - dy * inset))
        path.lineWidth = width
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
    }

    static func clipping(to rect: NSRect, radius: CGFloat, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func fillBar(_ rect: NSRect, fraction: Double, radius: CGFloat, lit: NSColor, ghost: NSColor) {
        clipping(to: rect, radius: radius) {
            ghost.setFill()
            rect.fill()
            lit.setFill()
            NSRect(x: rect.minX, y: rect.minY, width: rect.width * fraction, height: rect.height).fill()
        }
    }

    static func divider(at x: CGFloat, height: CGFloat, scale s: CGFloat, color: NSColor) {
        color.setFill()
        NSRect(x: x - 0.375, y: 10 * s, width: 0.75, height: max(0, height - 20 * s)).fill()
    }

    /// The bar's silhouette: one continuous bar (a pill when `rounded`) or `segments` blocks, whose corners
    /// are a subtle 30 percent of the smaller side, never a full circle.
    static func barPath(_ rect: NSRect, segments: Int, gap: CGFloat, rounded: Bool) -> NSBezierPath {
        let path = NSBezierPath()
        guard segments > 1 else {
            let radius = rounded ? rect.height / 2 : 0
            path.append(NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius))
            return path
        }
        let width = (rect.width - gap * CGFloat(segments - 1)) / CGFloat(segments)
        let radius = rounded ? min(width, rect.height) * 0.3 : 0
        for index in 0..<segments {
            let block = NSRect(x: rect.minX + CGFloat(index) * (width + gap), y: rect.minY,
                               width: width, height: rect.height)
            path.append(NSBezierPath(roundedRect: block, xRadius: radius, yRadius: radius))
        }
        return path
    }

    /// The bar silhouette each theme gives a usage bar: flat, pill, rounded ticks or square pixels.
    static func themedBarPath(_ rect: NSRect, theme: DocksideTheme, scale s: CGFloat) -> NSBezierPath {
        switch theme {
        case .material: barPath(rect, segments: 1, gap: 0, rounded: false)
        case .glass: barPath(rect, segments: 1, gap: 0, rounded: true)
        case .ticks: barPath(rect, segments: 10, gap: 1.2 * s, rounded: true)
        case .pixel: barPath(rect, segments: 10, gap: 1.7 * s, rounded: false)
        }
    }

    /// A crisp white pace needle with rounded caps and a soft dark halo so it reads on light and glass plates.
    static func paceNeedle(x: CGFloat, centerY: CGFloat, height: CGFloat, width: CGFloat, palette: DocksidePalette,
                           alpha: CGFloat = 1) {
        let needle = NSRect(x: x - width / 2, y: centerY - height / 2, width: width, height: height)
        let halo = needle.insetBy(dx: -width * 0.35, dy: -width * 0.35)
        NSColor.black.withAlphaComponent((palette.dark ? 0.5 : 0.35) * alpha).setFill()
        NSBezierPath(roundedRect: halo, xRadius: halo.width / 2, yRadius: halo.width / 2).fill()
        NSColor.white.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: needle, xRadius: width / 2, yRadius: width / 2).fill()
    }

    /// Ghost track, lit fill, and a brighter stretch where use runs past the even-pace mark, clipped to `clip`.
    static func fillUsageBar(_ rect: NSRect, clip: NSBezierPath, share: Double, pace: Double?,
                             lit: NSColor, ghost: NSColor, zone: NSColor? = nil) {
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()
        ghost.setFill()
        rect.fill()
        if let zone, let pace {
            zone.setFill()
            NSRect(x: rect.minX, y: rect.minY, width: rect.width * pace, height: rect.height).fill()
        }
        lit.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: rect.width * share, height: rect.height).fill()
        if let pace, share > pace {
            DocksidePalette.mix(lit, .white, 0.3).setFill()
            NSRect(x: rect.minX + rect.width * pace, y: rect.minY,
                   width: rect.width * (share - pace), height: rect.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A bold tabular number with an optional small muted unit, right-aligned to `right` and hanging from `top`.
/// Shrinks to fit `width` and returns the left edge of the number.
@discardableResult
func drawRightNumber(_ digits: String, unit: String?, right: CGFloat, top: CGFloat, width: CGFloat,
                     scale s: CGFloat, color: NSColor, unitColor: NSColor, digitSize: CGFloat, unitSize: CGFloat) -> CGFloat {
    var fit: CGFloat = 1
    while true {
        let digitFont = NSFont.monospacedDigitSystemFont(ofSize: digitSize * s * fit, weight: .bold)
        let unitFont = NSFont.systemFont(ofSize: unitSize * s * fit, weight: .semibold)
        let text = NSMutableAttributedString(string: digits, attributes: [
            .font: digitFont, .foregroundColor: color, .kern: -0.4 * s * fit])
        if let unit {
            text.append(NSAttributedString(string: unit, attributes: [.font: unitFont, .foregroundColor: unitColor,
                                                                      .kern: 0]))
        }
        let size = text.size()
        if size.width > width, fit > 0.5 {
            fit -= 0.05
            continue
        }
        let left = right - size.width
        text.draw(at: NSPoint(x: left, y: top - ceil(digitFont.ascender - digitFont.descender)))
        return left
    }
}
