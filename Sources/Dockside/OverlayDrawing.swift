import AppKit

func drawOverlayTile(_ rect: NSRect, palette: DocksidePalette) {
    let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
    palette.tile.setFill()
    path.fill()
    palette.border.setStroke()
    path.lineWidth = 0.75
    path.stroke()
}

/// One plotted Spark reading. `decode` is 0 while only prefill runs.
struct SparkPoint: Equatable {
    var decode: Double
    var prefill: Double = 0
    /// Estimated decode tok/s the prefill displaced.
    var prefillImpact: Double = 0
    var total: Double { decode + prefillImpact }
}

typealias SparkSample = MinuteSamples<SparkPoint?>.Sample

/// The runs of a minute chart inside its window, as ages and values. A nil or rejected value, or a silence longer
/// than `gapAfter`, ends a run.
private func minuteSegments<Value>(_ samples: [MinuteSamples<Value?>.Sample], now: Date, window: TimeInterval,
                                   gapAfter: TimeInterval?,
                                   isValid: (Value) -> Bool) -> [[(age: TimeInterval, value: Value)]] {
    var segments: [[(age: TimeInterval, value: Value)]] = []
    var run: [(age: TimeInterval, value: Value)] = []
    var lastAt: Date?
    func finish() {
        if !run.isEmpty { segments.append(run) }
        run = []
        lastAt = nil
    }
    for sample in samples {
        guard let value = sample.value, isValid(value) else {
            finish()
            continue
        }
        let age = now.timeIntervalSince(sample.at)
        guard (0...window).contains(age) else { continue }
        if let gapAfter, let previous = lastAt, sample.at.timeIntervalSince(previous) > gapAfter { finish() }
        run.append((age, value))
        lastAt = sample.at
    }
    finish()
    return segments
}

/// The chart's smoothing: a cubic from the path's current point `left` to `right`, level at both ends.
private func addSmoothCurve(_ path: CGMutablePath, from left: CGPoint, to right: CGPoint) {
    let midX = (left.x + right.x) / 2
    path.addCurve(to: right, control1: CGPoint(x: midX, y: left.y), control2: CGPoint(x: midX, y: right.y))
}

private func strokeGridLines(_ ctx: CGContext, levels: [Double], in rect: NSRect, base: CGFloat, direction: CGFloat,
                             palette: DocksidePalette) {
    ctx.setLineWidth(0.65)
    ctx.setStrokeColor(palette.border.cgColor)
    for level in levels {
        let y = base + direction * rect.height * level
        ctx.move(to: CGPoint(x: rect.minX, y: y))
        ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
    }
    ctx.strokePath()
}

private func strokeChartLine(_ ctx: CGContext, _ path: CGPath, color: NSColor) {
    ctx.addPath(path)
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(1.65)
    ctx.setLineCap(.round)
    ctx.strokePath()
}

private func fillChartDot(_ ctx: CGContext, at point: CGPoint, color: NSColor) {
    ctx.setFillColor(color.cgColor)
    ctx.fillEllipse(in: CGRect(x: point.x - 1.6, y: point.y - 1.6, width: 3.2, height: 3.2))
}

func drawMinuteChart(_ samples: [MinuteSamples<Double?>.Sample], now: Date, range: ClosedRange<Double>,
                     in rect: NSRect, color: NSColor, palette: DocksidePalette, flipped: Bool = false,
                     window: TimeInterval = 60, levels: [Double] = [0.0, 0.5, 1.0],
                     gapAfter: TimeInterval? = nil) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let base = flipped ? rect.maxY : rect.minY
    let direction: CGFloat = flipped ? -1 : 1
    ctx.saveGState()
    strokeGridLines(ctx, levels: levels, in: rect, base: base, direction: direction, palette: palette)
    for segment in minuteSegments(samples, now: now, window: window, gapAfter: gapAfter, isValid: { $0.isFinite }) {
        let points = segment.map { sample in
            let share = min(1, max(0, (sample.value - range.lowerBound) / (range.upperBound - range.lowerBound)))
            return CGPoint(x: rect.maxX - rect.width * sample.age / window, y: base + direction * share * rect.height)
        }
        if points.count == 1 {
            fillChartDot(ctx, at: points[0], color: color)
            continue
        }
        let stroke = CGMutablePath()
        stroke.move(to: points[0])
        for (left, right) in zip(points, points.dropFirst()) { addSmoothCurve(stroke, from: left, to: right) }
        if let fill = stroke.mutableCopy() {
            fill.addLine(to: CGPoint(x: points[points.count - 1].x, y: base))
            fill.addLine(to: CGPoint(x: points[0].x, y: base))
            fill.closeSubpath()
            ctx.addPath(fill)
            ctx.setFillColor(color.withAlphaComponent(0.15).cgColor)
            ctx.fillPath()
        }
        strokeChartLine(ctx, stroke, color: color)
    }
    ctx.restoreGState()
}

/// The Spark chart: decode resting on zero, so the axis reads decode speed exactly, with the estimated prefill
/// impact stacked on top of it.
func drawSparkStackChart(_ samples: [SparkSample], now: Date, top: Double, in rect: NSRect, decodeFill: CGFloat,
                         palette: DocksidePalette, window: TimeInterval, levels: [Double],
                         gapAfter: TimeInterval?) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    // Flipped coordinates: zero is the bottom edge.
    let base = rect.maxY
    ctx.saveGState()
    strokeGridLines(ctx, levels: levels, in: rect, base: base, direction: -1, palette: palette)
    let segments = minuteSegments(samples, now: now, window: window, gapAfter: gapAfter,
                                  isValid: { $0.total.isFinite })
    for segment in segments {
        func point(_ age: TimeInterval, _ value: Double) -> CGPoint {
            CGPoint(x: rect.maxX - rect.width * age / window, y: base - min(1, max(0, value / top)) * rect.height)
        }
        let lower = segment.map { point($0.age, $0.value.decode) }
        let upper = segment.map { point($0.age, $0.value.total) }
        if segment.count == 1 {
            if segment[0].value.decode > 0 { fillChartDot(ctx, at: lower[0], color: palette.spark) }
            if segment[0].value.prefillImpact > 0 { fillChartDot(ctx, at: upper[0], color: palette.amber) }
            continue
        }
        let last = segment.count - 1
        let green = CGMutablePath()
        green.move(to: CGPoint(x: lower[0].x, y: base))
        green.addLine(to: lower[0])
        for index in 1...last { addSmoothCurve(green, from: lower[index - 1], to: lower[index]) }
        green.addLine(to: CGPoint(x: lower[last].x, y: base))
        green.closeSubpath()
        ctx.addPath(green)
        ctx.setFillColor(palette.spark.withAlphaComponent(decodeFill).cgColor)
        ctx.fillPath()

        // Bounded by both curves, so the two fills never overlap.
        let amber = CGMutablePath()
        amber.move(to: upper[0])
        for index in 1...last { addSmoothCurve(amber, from: upper[index - 1], to: upper[index]) }
        amber.addLine(to: lower[last])
        for index in (0..<last).reversed() { addSmoothCurve(amber, from: lower[index + 1], to: lower[index]) }
        amber.closeSubpath()
        ctx.addPath(amber)
        ctx.setFillColor(palette.amber.withAlphaComponent(0.44).cgColor)
        ctx.fillPath()

        // Each line runs only over the stretches where its own layer has height.
        func line(_ points: [CGPoint], color: NSColor, shows: (SparkPoint) -> Bool) {
            let path = CGMutablePath()
            var drawing = false
            for index in 1...last {
                guard shows(segment[index - 1].value) || shows(segment[index].value) else {
                    drawing = false
                    continue
                }
                if !drawing { path.move(to: points[index - 1]) }
                addSmoothCurve(path, from: points[index - 1], to: points[index])
                drawing = true
            }
            strokeChartLine(ctx, path, color: color)
        }
        line(lower, color: palette.spark) { $0.decode > 0 }
        line(upper, color: palette.amber) { $0.prefillImpact > 0 }
    }
    ctx.restoreGState()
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
