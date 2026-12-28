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

private func strokeGridLines(_ ctx: CGContext, levels: [Double], in rect: NSRect, base: CGFloat,
                             palette: DocksidePalette) {
    ctx.setLineWidth(0.65)
    ctx.setStrokeColor(palette.border.cgColor)
    for level in levels {
        let y = base - rect.height * level
        ctx.move(to: CGPoint(x: rect.minX, y: y))
        ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
    }
    ctx.strokePath()
}

private func strokeChartLine(_ ctx: CGContext, _ path: CGPath, color: NSColor, cap: CGLineCap = .round) {
    ctx.addPath(path)
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(1.65)
    ctx.setLineCap(cap)
    ctx.setLineJoin(.round)
    ctx.strokePath()
}

private func fillChartDot(_ ctx: CGContext, at point: CGPoint, color: NSColor) {
    ctx.setFillColor(color.cgColor)
    ctx.fillEllipse(in: CGRect(x: point.x - 1.6, y: point.y - 1.6, width: 3.2, height: 3.2))
}

/// Draws a 60-second line chart in flipped coordinates.
func drawMinuteChart(_ samples: [MinuteSamples<Double?>.Sample], now: Date, range: ClosedRange<Double>,
                     in rect: NSRect, color: NSColor, palette: DocksidePalette,
                     levels: [Double] = [0.0, 0.5, 1.0]) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let base = rect.maxY
    ctx.saveGState()
    strokeGridLines(ctx, levels: levels, in: rect, base: base, palette: palette)
    for segment in minuteSegments(samples, now: now, window: 60, gapAfter: nil, isValid: { $0.isFinite }) {
        let points = segment.map { sample in
            let share = min(1, max(0, (sample.value - range.lowerBound) / (range.upperBound - range.lowerBound)))
            return CGPoint(x: rect.maxX - rect.width * sample.age / 60, y: base - share * rect.height)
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

/// The Spark chart: the estimated prefill impact rests on zero in amber, with decode speed stacked on top of it.
/// `live` is whether the Spark reading is current, so the newest run is still open at `now`.
func drawSparkStackChart(_ samples: [SparkSample], now: Date, top: Double, in rect: NSRect, decodeFill: CGFloat,
                         palette: DocksidePalette, window: TimeInterval, levels: [Double],
                         gapAfter: TimeInterval?, live: Bool) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    // Flipped coordinates: zero is the bottom edge.
    let base = rect.maxY
    ctx.saveGState()
    strokeGridLines(ctx, levels: levels, in: rect, base: base, palette: palette)
    let segments = minuteSegments(samples, now: now, window: window, gapAfter: gapAfter,
                                  isValid: { $0.total.isFinite })
    let shown = samples.filter { (0...window).contains(now.timeIntervalSince($0.at)) }
    // A run within this many seconds of either edge, with no break beyond it, carries on past what is plotted.
    let openSlack: TimeInterval = 25
    let baseRamp = min(window * 0.008, 12)
    for (number, readings) in segments.enumerated() {
        var segment = readings
        let first = readings[0], newest = readings[readings.count - 1]
        // Sharp edges to zero against a break. Drawing only: figures and scrub never see these points.
        if first.age < window - 1 {
            // Readings older than the window are not kept, so its oldest run was already going: hold it to the edge.
            if number == 0, shown.first?.value != nil, first.age >= window - openSlack {
                segment.insert((window, first.value), at: 0)
            } else {
                let gap = number > 0 ? segments[number - 1][segments[number - 1].count - 1].age - first.age : .infinity
                let ramp = min(baseRamp, window - first.age, gap * 0.35)
                segment.insert((first.age + ramp, SparkPoint(decode: 0)), at: 0)
            }
        }
        let next = number + 1 < segments.count ? segments[number + 1] : nil
        if next != nil || shown.last?.value == nil || !live || newest.age > openSlack {
            let gap = next.map { newest.age - $0[0].age } ?? .infinity
            let ramp = min(baseRamp, newest.age, gap * 0.35)
            if ramp > 0 { segment.append((newest.age - ramp, SparkPoint(decode: 0))) }
        }
        func point(_ age: TimeInterval, _ value: Double) -> CGPoint {
            CGPoint(x: rect.maxX - rect.width * age / window, y: base - min(1, max(0, value / top)) * rect.height)
        }
        let lower = segment.map { point($0.age, $0.value.prefillImpact) }
        let upper = segment.map { point($0.age, $0.value.total) }
        if segment.count == 1 {
            if segment[0].value.decode > 0 { fillChartDot(ctx, at: upper[0], color: palette.spark) }
            if segment[0].value.prefillImpact > 0 { fillChartDot(ctx, at: lower[0], color: palette.amber) }
            continue
        }
        let last = segment.count - 1
        func activeRuns(where shows: (SparkPoint) -> Bool) -> [ClosedRange<Int>] {
            var runs: [ClosedRange<Int>] = []
            var start: Int?
            for index in 1...last {
                if shows(segment[index - 1].value) || shows(segment[index].value) {
                    if start == nil { start = index - 1 }
                } else if let open = start {
                    runs.append(open...(index - 1))
                    start = nil
                }
            }
            if let open = start { runs.append(open...last) }
            return runs
        }

        let deviceScale = max(1, abs(ctx.convertToDeviceSpace(CGSize(width: 1, height: 0)).width))
        func clipInternal(_ run: ClosedRange<Int>, points: [CGPoint], _ draw: () -> Void) {
            guard run.lowerBound > 0 || run.upperBound < last else {
                draw()
                return
            }
            // Snap internal layer boundaries inward to integer device pixels so 2x antialiasing cannot bridge a gap.
            // If inward rounding collapses an isolated interior reading to zero width, preserve its single pixel column.
            let leftX = run.lowerBound > 0 ? ceil(points[run.lowerBound].x * deviceScale) / deviceScale : rect.minX - 4
            let rightX = run.upperBound < last ? floor(points[run.upperBound].x * deviceScale) / deviceScale : rect.maxX + 4
            let clipLeft: CGFloat
            let clipRight: CGFloat
            if rightX > leftX {
                clipLeft = leftX
                clipRight = rightX
            } else {
                let activeX = points[(run.lowerBound + run.upperBound) / 2].x
                clipLeft = floor(activeX * deviceScale) / deviceScale
                clipRight = clipLeft + 1 / deviceScale
            }
            ctx.saveGState()
            ctx.clip(to: CGRect(x: clipLeft, y: rect.minY - 4, width: clipRight - clipLeft, height: rect.height + 8))
            draw()
            ctx.restoreGState()
        }

        let amberRuns = activeRuns { $0.prefillImpact > 0 }
        for run in amberRuns {
            let amber = CGMutablePath()
            amber.move(to: CGPoint(x: lower[run.lowerBound].x, y: base))
            amber.addLine(to: lower[run.lowerBound])
            for index in (run.lowerBound + 1)...run.upperBound {
                addSmoothCurve(amber, from: lower[index - 1], to: lower[index])
            }
            amber.addLine(to: CGPoint(x: lower[run.upperBound].x, y: base))
            amber.closeSubpath()
            clipInternal(run, points: lower) {
                ctx.addPath(amber)
                ctx.setFillColor(palette.amber.withAlphaComponent(0.44).cgColor)
                ctx.fillPath()
            }
        }

        // Bounded by both curves, so the two fills never overlap.
        let greenRuns = activeRuns { $0.decode > 0 }
        for run in greenRuns {
            let green = CGMutablePath()
            green.move(to: upper[run.lowerBound])
            for index in (run.lowerBound + 1)...run.upperBound {
                addSmoothCurve(green, from: upper[index - 1], to: upper[index])
            }
            green.addLine(to: lower[run.upperBound])
            for index in (run.lowerBound..<run.upperBound).reversed() {
                addSmoothCurve(green, from: lower[index + 1], to: lower[index])
            }
            green.closeSubpath()
            clipInternal(run, points: upper) {
                ctx.addPath(green)
                ctx.setFillColor(palette.spark.withAlphaComponent(decodeFill).cgColor)
                ctx.fillPath()
            }
        }

        // Each line runs only over stretches where its own layer has height. Butt caps and pixel-snapped clipping at
        // internal transition boundaries keep steep strokes from bleeding into adjacent clean or prefill-only intervals.
        func strokeRuns(_ runs: [ClosedRange<Int>], points: [CGPoint], color: NSColor) {
            for run in runs {
                let path = CGMutablePath()
                path.move(to: points[run.lowerBound])
                for index in (run.lowerBound + 1)...run.upperBound {
                    addSmoothCurve(path, from: points[index - 1], to: points[index])
                }
                clipInternal(run, points: points) {
                    strokeChartLine(ctx, path, color: color, cap: .butt)
                }
            }
        }
        strokeRuns(greenRuns, points: upper, color: palette.spark)
        // Amber last, so a small impact stays visible under the decode line.
        strokeRuns(amberRuns, points: lower, color: palette.amber)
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

/// The frame a chart tooltip occupies beside the pointer line at `x`, staying clear of `avoid` (such as scrub dots
/// offset slightly from `x`) and flipping to the left near the chart's right edge. Flipped coordinates.
func chartTooltipFrame(_ lines: [TooltipLine], at x: CGFloat, avoiding avoid: ClosedRange<CGFloat>? = nil,
                       avoidingY avoidY: ClosedRange<CGFloat>? = nil, in rect: NSRect) -> NSRect {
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
    let rightStart = max(x + 12, (avoid?.upperBound ?? x) + 8)
    let leftEnd = min(x - 12, (avoid?.lowerBound ?? x) - 8)
    let originX: CGFloat
    var squeezed = false
    if rightStart + tipWidth <= rect.maxX {
        originX = rightStart
    } else if leftEnd - tipWidth >= rect.minX {
        originX = leftEnd - tipWidth
    } else {
        squeezed = true
        let rightSpace = rect.maxX - rightStart
        let leftSpace = leftEnd - rect.minX
        originX = rightSpace >= leftSpace ? min(rightStart, rect.maxX - tipWidth) : max(rect.minX, leftEnd - tipWidth)
    }
    let defaultY = min(rect.minY + 26, max(rect.minY + 4, rect.maxY - height - 4))
    let originY: CGFloat
    if squeezed, let avoidY, let avoid, originX <= avoid.upperBound + 4, originX + tipWidth >= avoid.lowerBound - 4 {
        let below = avoidY.upperBound + 8
        let above = avoidY.lowerBound - 8 - height
        if below + height <= rect.maxY - 2 {
            originY = below
        } else if above >= rect.minY + 2 {
            originY = above
        } else {
            let bottomY = max(rect.minY + 2, rect.maxY - height - 2)
            let topY = rect.minY + 2
            originY = (bottomY - avoidY.upperBound) >= (avoidY.lowerBound - (topY + height)) ? bottomY : topY
        }
    } else {
        originY = defaultY
    }
    return NSRect(x: originX, y: originY, width: tipWidth, height: height)
}

/// Draws a scrub tooltip beside the pointer line at `x`, flipping to the left near the chart's right edge.
/// The first line is the bold heading. Flipped coordinates.
func drawChartTooltip(_ lines: [TooltipLine], at x: CGFloat, avoiding avoid: ClosedRange<CGFloat>? = nil,
                      avoidingY avoidY: ClosedRange<CGFloat>? = nil, in rect: NSRect, palette: DocksidePalette) {
    let font = NSFont.systemFont(ofSize: 10.5)
    let boldFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    let tip = chartTooltipFrame(lines, at: x, avoiding: avoid, avoidingY: avoidY, in: rect)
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
