import AppKit

/// Small drawing helpers the usage bubble and the system strip share: LED-style ticks
/// that light up fractionally, and clean gutters around the pace needle.
enum CockpitDraw {
    /// How lit tick `index` of `count` is for a fill `fraction` of the whole. A partly
    /// covered leading tick takes its coverage as alpha with a 0.35 floor, so the fill
    /// still reads honestly; an uncovered tick is 0.
    static func litAlpha(index: Int, count: Int, fraction: Double) -> CGFloat {
        let coverage = min(1, max(0, fraction)) * Double(count) - Double(index)
        if coverage >= 1 { return 1 }
        if coverage <= 0 { return 0 }
        return CGFloat(max(0.35, coverage))
    }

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

    /// Runs `body` with `gutter` cut out of the drawing, or plainly with none.
    static func clipping(out gutter: NSRect?, _ body: () -> Void) {
        guard let gutter else { return body() }
        NSGraphicsContext.saveGraphicsState()
        let path = NSBezierPath(rect: NSRect(x: gutter.minX - 4000, y: gutter.minY - 4000,
                                             width: 8000 + gutter.width, height: 8000 + gutter.height))
        path.appendRect(gutter)
        path.windingRule = .evenOdd
        path.addClip()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Runs `body` clipped to a capsule.
    static func clipping(toCapsule rect: NSRect, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).addClip()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A horizontal 20-style gauge in the given theme: `count` slots, the first
    /// `fraction` of them lit in `lit`, the rest in `ghost`.
    static func drawBar(in rect: NSRect, count: Int, fraction: Double?, theme: DocksideTheme,
                        lit: NSColor, ghost: NSColor, scale s: CGFloat) {
        guard rect.width > 0, rect.height > 0, count > 0 else { return }
        let fraction = min(1, max(0, fraction ?? 0))
        switch theme {
        case .ticks:
            let pitch = rect.width / CGFloat(count)
            let width = min(max(1, pitch - 0.9), 1.7 * s)
            for index in 0..<count {
                let x = rect.minX + (CGFloat(index) + 0.5) * pitch
                roundTick(from: NSPoint(x: x, y: rect.minY), to: NSPoint(x: x, y: rect.maxY),
                          width: width, color: ghost)
                let alpha = litAlpha(index: index, count: count, fraction: fraction)
                if alpha > 0 {
                    roundTick(from: NSPoint(x: x, y: rect.minY), to: NSPoint(x: x, y: rect.maxY),
                              width: width, color: lit.withAlphaComponent(lit.alphaComponent * alpha))
                }
            }
        case .pixel:
            let pitch = rect.width / CGFloat(count)
            for index in 0..<count {
                let cell = NSRect(x: rect.minX + CGFloat(index) * pitch, y: rect.minY,
                                  width: max(0.5, pitch - 1), height: rect.height)
                ghost.setFill()
                cell.fill()
                let alpha = litAlpha(index: index, count: count, fraction: fraction)
                if alpha > 0 {
                    lit.withAlphaComponent(lit.alphaComponent * alpha).setFill()
                    cell.fill()
                }
            }
        case .glass:
            clipping(toCapsule: rect) {
                ghost.setFill()
                rect.fill()
                lit.setFill()
                NSRect(x: rect.minX, y: rect.minY, width: rect.width * fraction, height: rect.height).fill()
            }
        case .material:
            let rail = NSRect(x: rect.minX, y: rect.midY - 1.5, width: rect.width, height: 3)
            ghost.setFill()
            rail.fill()
            lit.setFill()
            NSRect(x: rail.minX, y: rail.minY, width: rail.width * fraction, height: rail.height).fill()
        }
    }
}
