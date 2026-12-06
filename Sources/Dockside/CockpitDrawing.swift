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

    /// Clip each cut independently so overlapping cuts still reveal the backdrop.
    static func clipping(out cuts: [NSRect], within rect: NSRect, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        for cut in cuts {
            let path = NSBezierPath(rect: rect)
            path.appendRect(cut.intersection(rect))
            path.windingRule = .evenOdd
            path.addClip()
        }
        body()
        NSGraphicsContext.restoreGraphicsState()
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
}
