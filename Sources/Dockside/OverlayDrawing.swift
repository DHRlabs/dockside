import AppKit

func drawOverlayTile(_ rect: NSRect, palette: DocksidePalette) {
    let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
    palette.tile.setFill()
    path.fill()
    palette.border.setStroke()
    path.lineWidth = 0.75
    path.stroke()
}

func drawMinuteChart(_ samples: [MinuteSamples<Double?>.Sample], now: Date, range: ClosedRange<Double>,
                     in rect: NSRect, color: NSColor, palette: DocksidePalette, flipped: Bool = false,
                     window: TimeInterval = 60, levels: [Double] = [0.0, 0.5, 1.0]) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let base = flipped ? rect.maxY : rect.minY
    let direction: CGFloat = flipped ? -1 : 1
    ctx.saveGState()
    ctx.setLineWidth(0.65)
    ctx.setStrokeColor(palette.border.cgColor)
    for level in levels {
        let y = base + direction * rect.height * level
        ctx.move(to: CGPoint(x: rect.minX, y: y))
        ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
    }
    ctx.strokePath()

    var points: [CGPoint] = []
    func drawSegment() {
        guard let first = points.first, let last = points.last else { return }
        if points.count == 1 {
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: first.x - 1.6, y: first.y - 1.6, width: 3.2, height: 3.2))
            return
        }
        let stroke = CGMutablePath()
        stroke.move(to: first)
        for (left, right) in zip(points, points.dropFirst()) {
            let midX = (left.x + right.x) / 2
            stroke.addCurve(to: right, control1: CGPoint(x: midX, y: left.y), control2: CGPoint(x: midX, y: right.y))
        }
        if let fill = stroke.mutableCopy() {
            fill.addLine(to: CGPoint(x: last.x, y: base))
            fill.addLine(to: CGPoint(x: first.x, y: base))
            fill.closeSubpath()
            ctx.addPath(fill)
            ctx.setFillColor(color.withAlphaComponent(0.15).cgColor)
            ctx.fillPath()
        }
        ctx.addPath(stroke)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.65)
        ctx.setLineCap(.round)
        ctx.strokePath()
    }

    for sample in samples {
        guard let value = sample.value, value.isFinite else {
            drawSegment()
            points.removeAll(keepingCapacity: true)
            continue
        }
        let age = now.timeIntervalSince(sample.at)
        guard (0...window).contains(age) else { continue }
        let share = min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound)))
        points.append(CGPoint(x: rect.maxX - rect.width * age / window, y: base + direction * share * rect.height))
    }
    drawSegment()
    ctx.restoreGState()
}
