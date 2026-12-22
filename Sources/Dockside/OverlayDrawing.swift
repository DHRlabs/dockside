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
                     window: TimeInterval = 60, levels: [Double] = [0.0, 0.5, 1.0],
                     gapAfter: TimeInterval? = nil) {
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
    var lastAt: Date?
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
            lastAt = nil
            continue
        }
        let age = now.timeIntervalSince(sample.at)
        guard (0...window).contains(age) else { continue }
        if let gapAfter, let previous = lastAt, sample.at.timeIntervalSince(previous) > gapAfter {
            drawSegment()
            points.removeAll(keepingCapacity: true)
        }
        let share = min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound)))
        points.append(CGPoint(x: rect.maxX - rect.width * age / window, y: base + direction * share * rect.height))
        lastAt = sample.at
    }
    drawSegment()
    ctx.restoreGState()
}

/// Rings the samples of a minute chart taken at the `marked` times, at the points its line passes through.
func drawMinuteMarks(_ samples: [MinuteSamples<Double?>.Sample], at marked: Set<Date>, now: Date,
                     range: ClosedRange<Double>, in rect: NSRect, color: NSColor, fill: NSColor, radius: CGFloat,
                     flipped: Bool = false, window: TimeInterval = 60) {
    let base = flipped ? rect.maxY : rect.minY
    let direction: CGFloat = flipped ? -1 : 1
    for sample in samples where marked.contains(sample.at) {
        let age = now.timeIntervalSince(sample.at)
        guard let value = sample.value, value.isFinite, (0...window).contains(age) else { continue }
        let share = min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound)))
        let center = NSPoint(x: rect.maxX - rect.width * age / window, y: base + direction * share * rect.height)
        let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                               width: 2 * radius, height: 2 * radius))
        fill.setFill()
        ring.fill()
        color.setStroke()
        ring.lineWidth = 1
        ring.stroke()
    }
}

/// One line of a chart tooltip: an optional color swatch, a label, and a bold value.
struct TooltipLine {
    var color: NSColor?
    var label: String
    var value: String?

    var text: String { value.map { label.isEmpty ? $0 : "\(label) \($0)" } ?? label }
}

/// Draws a scrub tooltip beside the pointer line at `x`, flipping to the left near the chart's right edge.
/// The first line is the bold heading. Flipped coordinates.
func drawChartTooltip(_ lines: [TooltipLine], at x: CGFloat, in rect: NSRect, palette: DocksidePalette) {
    let font = NSFont.systemFont(ofSize: 10.5)
    let boldFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    func width(_ index: Int, _ tip: TooltipLine) -> CGFloat {
        let head = ceil(textSize(tip.label, font: index == 0 ? boldFont : font).width)
        let value = tip.value.map { ceil(textSize(" " + $0, font: boldFont).width) } ?? 0
        return head + value + (tip.color == nil ? 0 : 12)
    }
    let contentWidth = lines.enumerated().map { width($0.offset, $0.element) }.max() ?? 60
    let tipWidth = contentWidth + 16
    let height = CGFloat(lines.count) * 15 + 12
    var left = x + 12
    if left + tipWidth > rect.maxX { left = x - 12 - tipWidth }
    let tip = NSRect(x: max(rect.minX, left), y: rect.minY + 26, width: tipWidth, height: height)
    let path = NSBezierPath(roundedRect: tip, xRadius: 8, yRadius: 8)
    palette.plate.setFill()
    path.fill()
    palette.border.withAlphaComponent(0.5).setStroke()
    path.lineWidth = 0.75
    path.stroke()
    for (index, row) in lines.enumerated() {
        let centerY = tip.minY + 13.5 + CGFloat(index) * 15
        var cursor = tip.minX + 8
        if let swatch = row.color {
            swatch.setFill()
            NSBezierPath(roundedRect: NSRect(x: cursor, y: centerY - 3.5, width: 7, height: 7), xRadius: 2, yRadius: 2).fill()
            cursor += 12
        }
        let rowFont = index == 0 ? boldFont : font
        let headWidth = ceil(textSize(row.label, font: rowFont).width)
        let textHeight = ceil(rowFont.ascender - rowFont.descender)
        drawText(row.label, in: NSRect(x: cursor, y: centerY - textHeight / 2, width: headWidth + 2, height: textHeight),
                 font: rowFont, color: index == 0 ? palette.primary : palette.secondary)
        if let value = row.value {
            let valueHeight = ceil(boldFont.ascender - boldFont.descender)
            drawText(value, in: NSRect(x: cursor + headWidth + 4, y: centerY - valueHeight / 2,
                                       width: tip.maxX - cursor - headWidth - 8, height: valueHeight),
                     font: boldFont, color: palette.primary)
        }
    }
}
