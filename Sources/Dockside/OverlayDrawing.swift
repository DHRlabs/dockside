import AppKit

func drawOverlayTile(_ rect: NSRect, palette: DocksidePalette) {
    let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
    palette.tile.setFill()
    path.fill()
    palette.border.setStroke()
    path.lineWidth = 0.75
    path.stroke()
}

/// One plotted Spark reading: decode tok/s, or nil for a break.
typealias SparkSample = MinuteSamples<Double?>.Sample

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

/// One contiguous run of valid Spark samples inside the chart window, together with the nearest explicit gap
/// (`nil` or invalid sample) inside the window on either side of the run.
private struct SparkSegment {
    var readings: [(age: TimeInterval, value: Double)]
    var leftGapAge: TimeInterval?
    var rightGapAge: TimeInterval?
}

private func sparkSegments(_ samples: [SparkSample], now: Date, window: TimeInterval,
                           gapAfter: TimeInterval?) -> [SparkSegment] {
    var segments: [SparkSegment] = []
    var run: [(age: TimeInterval, value: Double)] = []
    var lastAt: Date?
    var openLeftGapAge: TimeInterval?
    var pendingGapAge: TimeInterval?
    func finish(rightGapAge: TimeInterval? = nil) {
        if !run.isEmpty {
            segments.append(SparkSegment(readings: run, leftGapAge: openLeftGapAge, rightGapAge: rightGapAge))
        }
        run = []
        lastAt = nil
        openLeftGapAge = nil
    }
    for sample in samples {
        let age = now.timeIntervalSince(sample.at)
        let inWindow = (0...window).contains(age)
        guard let value = sample.value, value.isFinite, value > 0 else {
            finish(rightGapAge: inWindow ? age : nil)
            if inWindow { pendingGapAge = age }
            continue
        }
        guard inWindow else { continue }
        if let gapAfter, let previous = lastAt, sample.at.timeIntervalSince(previous) > gapAfter {
            finish(rightGapAge: nil)
            pendingGapAge = nil
        }
        if run.isEmpty {
            openLeftGapAge = pendingGapAge
            pendingGapAge = nil
        }
        run.append((age, value))
        lastAt = sample.at
    }
    finish(rightGapAge: nil)
    return segments
}

/// The Spark chart: decode speed in green.
/// `live` is whether Spark has live chart activity right now, so the newest run stays open at `now`.
func drawSparkChart(_ samples: [SparkSample], now: Date, top: Double, in rect: NSRect, decodeFill: CGFloat,
                    palette: DocksidePalette, window: TimeInterval, levels: [Double],
                    gapAfter: TimeInterval?, live: Bool) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    // Flipped coordinates: zero is the bottom edge.
    let base = rect.maxY
    ctx.saveGState()
    strokeGridLines(ctx, levels: levels, in: rect, base: base, palette: palette)
    let segments = sparkSegments(samples, now: now, window: window, gapAfter: gapAfter)
    let deviceScale = max(1, abs(ctx.convertToDeviceSpace(CGSize(width: 1, height: 0)).width))
    func xForAge(_ age: TimeInterval) -> CGFloat { rect.maxX - rect.width * age / window }
    func ageForX(_ x: CGFloat) -> TimeInterval { Double((rect.maxX - x) / rect.width) * window }
    let clipTop = rect.minY - 2
    let clipBottom = base
    // A run within this many seconds of either edge, with no break beyond it, carries on past what is plotted.
    let openSlack: TimeInterval = 25
    let baseRamp = min(window * 0.008, 12)
    let plotLeftPx = Int(ceil(rect.minX * deviceScale))
    let plotRightPx = max(plotLeftPx + 1, Int(floor(rect.maxX * deviceScale)))
    func pixelColumn(forAge age: TimeInterval) -> Int {
        min(plotRightPx - 1, max(plotLeftPx, Int(floor(xForAge(age) * deviceScale))))
    }

    func drawCollapsedColumn(_ col: Int, peak: Double) {
        let minBar: CGFloat = 1.65
        let y = max(clipTop, min(base - minBar, base - min(1, max(0, peak / top)) * rect.height))
        ctx.setFillColor(palette.spark.cgColor)
        ctx.fill(CGRect(x: CGFloat(col) / deviceScale, y: y, width: 1 / deviceScale, height: max(0, base - y)))
    }

    // Exact non-shifting device-pixel ranges for every segment's active readings.
    let activeRanges: [(left: Int, right: Int)] = segments.map { info in
        let l = pixelColumn(forAge: info.readings[0].age)
        let r = max(l + 1, min(plotRightPx, pixelColumn(forAge: info.readings[info.readings.count - 1].age) + 1))
        return (l, r)
    }

    // Columns where two segments collide are owned exclusively by column aggregation (zero shifting, zero drift).
    var sharedColumns = Set<Int>()
    if activeRanges.count > 1 {
        for index in 0..<(activeRanges.count - 1) {
            if activeRanges[index + 1].left < activeRanges[index].right {
                sharedColumns.insert(activeRanges[index + 1].left)
            }
        }
    }

    struct SegmentBounds {
        var left: Int
        var right: Int
        var openLeft: Bool
        var openRight: Bool
    }

    let bounds: [SegmentBounds] = segments.enumerated().map { number, info in
        let active = activeRanges[number]
        let openLeft = number == 0 && info.leftGapAge == nil && !sharedColumns.contains(active.left)
        let openRight = number + 1 == segments.count && info.rightGapAge == nil && !sharedColumns.contains(active.right - 1)

        var left: Int
        if number == 0 {
            if let leftGap = info.leftGapAge {
                let gapCol = pixelColumn(forAge: leftGap)
                left = gapCol < active.left ? gapCol + 1 : active.left
            } else {
                left = plotLeftPx
            }
        } else {
            let prev = activeRanges[number - 1]
            if active.left > prev.right {
                let gapAge = info.leftGapAge ?? segments[number - 1].rightGapAge
                    ?? ((segments[number - 1].readings.last!.age + info.readings[0].age) / 2)
                let sep = min(active.left - 1, max(prev.right, pixelColumn(forAge: gapAge)))
                left = sep + 1
            } else {
                left = active.left
            }
        }

        var right: Int
        if number + 1 == segments.count {
            if let rightGap = info.rightGapAge {
                let gapCol = pixelColumn(forAge: rightGap)
                right = gapCol >= active.right ? gapCol : active.right
            } else {
                right = plotRightPx
            }
        } else {
            let next = activeRanges[number + 1]
            if next.left > active.right {
                let gapAge = info.rightGapAge ?? segments[number + 1].leftGapAge
                    ?? ((info.readings.last!.age + segments[number + 1].readings[0].age) / 2)
                let sep = min(next.left - 1, max(active.right, pixelColumn(forAge: gapAge)))
                right = sep
            } else {
                right = active.right
            }
        }

        if sharedColumns.contains(active.left) {
            left = max(left, active.left + 1)
        }
        if sharedColumns.contains(active.right - 1) {
            right = min(right, active.right - 1)
        }
        return SegmentBounds(left: left, right: right, openLeft: openLeft, openRight: openRight)
    }

    var collapsedColumns: [Int: [Double]] = [:]

    for (number, info) in segments.enumerated() {
        let bound = bounds[number]
        for reading in info.readings {
            let col = pixelColumn(forAge: reading.age)
            if sharedColumns.contains(col) || bound.right - bound.left <= 1 {
                collapsedColumns[col, default: []].append(reading.value)
            }
        }
        guard bound.right - bound.left >= 2 else { continue }

        var segment = info.readings
        let first = info.readings[0], newest = info.readings[info.readings.count - 1]
        let previous = number > 0 ? segments[number - 1].readings : nil
        let next = number + 1 < segments.count ? segments[number + 1].readings : nil
        let segClipLeft = bound.openLeft ? rect.minX - 4 : CGFloat(bound.left) / deviceScale
        let segClipRight = bound.openRight ? rect.maxX + 4 : CGFloat(bound.right) / deviceScale

        // Sharp edges to zero against a break. Drawing only: figures and scrub never see these points.
        if first.age < window {
            // Readings older than the window are not kept, so its oldest run was already going: hold it to the edge.
            if number == 0, info.leftGapAge == nil, first.age >= window - openSlack {
                segment.insert((window, first.value), at: 0)
            } else {
                let segGap = previous?.last.map { $0.age - first.age } ?? .infinity
                let explicitGap = info.leftGapAge.map { max(0, $0 - first.age) } ?? .infinity
                let clipLimit = (info.leftGapAge != nil || previous != nil)
                    ? max(0, ageForX(segClipLeft) - first.age) : .infinity
                let ramp = min(baseRamp, window - first.age, segGap * 0.35, explicitGap, clipLimit)
                if ramp > 0 { segment.insert((first.age + ramp, 0), at: 0) }
            }
        }
        let liveCutoff = SparkStatus.speedSampleAge.upperBound
        if next != nil || info.rightGapAge != nil || !live || newest.age > liveCutoff {
            let segGap = next?.first.map { newest.age - $0.age } ?? .infinity
            let explicitGap = info.rightGapAge.map { max(0, newest.age - $0) } ?? .infinity
            let clipLimit = (info.rightGapAge != nil || next != nil)
                ? max(0, newest.age - ageForX(segClipRight)) : .infinity
            let ramp = min(baseRamp, newest.age, segGap * 0.35, explicitGap, clipLimit)
            if ramp > 0 { segment.append((newest.age - ramp, 0)) }
        }
        let points = segment.map {
            CGPoint(x: xForAge($0.age), y: base - min(1, max(0, $0.value / top)) * rect.height)
        }
        // If the entire segment's geometry spans less than one device pixel, render at its true column(s).
        if segment.count == 1 || (points[points.count - 1].x - points[0].x) < 1.0 / deviceScale {
            for reading in info.readings {
                let col = pixelColumn(forAge: reading.age)
                if !sharedColumns.contains(col) {
                    collapsedColumns[col, default: []].append(reading.value)
                }
            }
            continue
        }

        // A change of reading narrower than a stroke would paint over its lower neighbor, so those columns are
        // drawn as measured bars and the curve is kept out of them.
        let shiftThreshold = max(0.001, top * 0.05)
        var overrideCols = Set<Int>()
        func override(_ col: Int) {
            if !sharedColumns.contains(col), col >= bound.left, col < bound.right { overrideCols.insert(col) }
        }
        var columnFirst: [Int: Double] = [:]
        for reading in info.readings {
            let col = pixelColumn(forAge: reading.age)
            if let existing = columnFirst[col] {
                if abs(reading.value - existing) > shiftThreshold { override(col) }
            } else {
                columnFirst[col] = reading.value
            }
        }
        for (a, b) in zip(info.readings, info.readings.dropFirst())
        where abs(b.value - a.value) > shiftThreshold && xForAge(b.age) - xForAge(a.age) < 2.0 {
            override(pixelColumn(forAge: a.age))
            override(pixelColumn(forAge: b.age))
        }
        for reading in info.readings {
            let col = pixelColumn(forAge: reading.age)
            if overrideCols.contains(col) { collapsedColumns[col, default: []].append(reading.value) }
        }

        // Contiguous clip rects between the override columns, so continuous fills and strokes never touch them.
        var nonOverrideRects: [CGRect] = []
        var runStart = bound.left
        for col in overrideCols.sorted() + [bound.right] {
            if col > runStart {
                let l = runStart == bound.left ? segClipLeft : CGFloat(runStart) / deviceScale
                let r = col == bound.right ? segClipRight : CGFloat(col) / deviceScale
                // Vertical clip stops at `base` so horizontal ramp tails never paint below the plot baseline.
                nonOverrideRects.append(CGRect(x: l, y: clipTop, width: r - l, height: clipBottom - clipTop))
            }
            runStart = col + 1
        }
        guard !nonOverrideRects.isEmpty else { continue }

        let line = CGMutablePath()
        line.move(to: points[0])
        for (left, right) in zip(points, points.dropFirst()) { addSmoothCurve(line, from: left, to: right) }
        let area = CGMutablePath()
        area.move(to: CGPoint(x: points[0].x, y: base))
        area.addLine(to: points[0])
        for (left, right) in zip(points, points.dropFirst()) { addSmoothCurve(area, from: left, to: right) }
        area.addLine(to: CGPoint(x: points[points.count - 1].x, y: base))
        area.closeSubpath()

        ctx.saveGState()
        ctx.clip(to: nonOverrideRects)
        ctx.addPath(area)
        ctx.setFillColor(palette.spark.withAlphaComponent(decodeFill).cgColor)
        ctx.fillPath()
        // Butt caps keep steep strokes from bleeding past a break.
        strokeChartLine(ctx, line, color: palette.spark, cap: .butt)
        ctx.restoreGState()
    }

    for col in collapsedColumns.keys.sorted() {
        drawCollapsedColumn(col, peak: collapsedColumns[col]!.max() ?? 0)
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

private struct TooltipLayout {
    var frame: NSRect
    var fontSize: CGFloat
    var rowHeight: CGFloat
    var padX: CGFloat
    var padY: CGFloat
    var swatchSpace: CGFloat
    var swatchSize: CGFloat
}

private func chartTooltipLayout(_ lines: [TooltipLine], at x: CGFloat, avoiding avoid: ClosedRange<CGFloat>? = nil,
                                avoidingY avoidY: ClosedRange<CGFloat>? = nil, in rect: NSRect) -> TooltipLayout {
    func measure(fontSize: CGFloat, rowHeight: CGFloat, padX: CGFloat, padY: CGFloat)
        -> (width: CGFloat, height: CGFloat, swatchSpace: CGFloat, swatchSize: CGFloat) {
        let font = NSFont.systemFont(ofSize: fontSize)
        let boldFont = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let swatchSize: CGFloat = fontSize >= 9.5 ? 7 : 6
        let swatchSpace: CGFloat = swatchSize + 5
        func width(_ index: Int, _ tip: TooltipLine) -> CGFloat {
            let head = ceil(textSize(tip.label, font: index == 0 ? boldFont : font).width)
            let value = tip.value.map { ceil(textSize(" " + $0, font: boldFont).width) } ?? 0
            return head + value + (tip.color == nil ? 0 : swatchSpace)
        }
        let contentWidth = lines.enumerated().map { width($0.offset, $0.element) }.max() ?? 60
        return (contentWidth + padX * 2, CGFloat(lines.count) * rowHeight + padY * 2, swatchSpace, swatchSize)
    }

    func defaultY(height: CGFloat) -> CGFloat {
        min(rect.minY + 26, max(rect.minY + 4, rect.maxY - height - 4))
    }

    func placeHorizontal(width: CGFloat, height: CGFloat, dotClearance: CGFloat, pointerClearance: CGFloat?) -> NSRect? {
        let rightStart = max(pointerClearance.map { x + $0 } ?? -.infinity, (avoid?.upperBound ?? x) + dotClearance)
        let leftEnd = min(pointerClearance.map { x - $0 } ?? .infinity, (avoid?.lowerBound ?? x) - dotClearance)
        if rightStart + width <= rect.maxX {
            return NSRect(x: rightStart, y: defaultY(height: height), width: width, height: height)
        }
        if leftEnd - width >= rect.minX {
            return NSRect(x: leftEnd - width, y: defaultY(height: height), width: width, height: height)
        }
        return nil
    }

    func placeVertical(width: CGFloat, height: CGFloat, dotClearance: CGFloat) -> NSRect? {
        guard let avoidY else { return nil }
        let rightStart = max(x + 12, (avoid?.upperBound ?? x) + dotClearance)
        let leftEnd = min(x - 12, (avoid?.lowerBound ?? x) - dotClearance)
        let rightSpace = rect.maxX - rightStart
        let leftSpace = leftEnd - rect.minX
        let originX = rightSpace >= leftSpace ? min(rightStart, rect.maxX - width) : max(rect.minX, leftEnd - width)
        guard originX >= rect.minX, originX + width <= rect.maxX else { return nil }
        let below = avoidY.upperBound + dotClearance
        if below + height <= rect.maxY - 2 {
            return NSRect(x: originX, y: below, width: width, height: height)
        }
        let above = avoidY.lowerBound - dotClearance - height
        if above >= rect.minY + 2 {
            return NSRect(x: originX, y: above, width: width, height: height)
        }
        let betweenTop = avoidY.lowerBound + dotClearance
        let betweenBottom = avoidY.upperBound - dotClearance
        if betweenBottom - betweenTop >= height {
            return NSRect(x: originX, y: betweenTop + (betweenBottom - betweenTop - height) / 2,
                          width: width, height: height)
        }
        return nil
    }

    let base = measure(fontSize: 10.5, rowHeight: 15, padX: 8, padY: 6)
    if let frame = placeHorizontal(width: base.width, height: base.height, dotClearance: 8, pointerClearance: 12)
        ?? placeHorizontal(width: base.width, height: base.height, dotClearance: 5.5, pointerClearance: nil)
        ?? placeVertical(width: base.width, height: base.height, dotClearance: 8)
        ?? placeVertical(width: base.width, height: base.height, dotClearance: 5.5) {
        return TooltipLayout(frame: frame, fontSize: 10.5, rowHeight: 15, padX: 8, padY: 6,
                             swatchSpace: base.swatchSpace, swatchSize: base.swatchSize)
    }

    // Compact font and padding progressively when extreme values squeeze the tooltip against the scrub dots.
    for fontSize: CGFloat in [10.0, 9.5, 9.0, 8.5, 8.0, 7.5] {
        let rowHeight = ceil(fontSize * 1.32) + 1
        let padX: CGFloat = 6
        let padY: CGFloat = 5
        let m = measure(fontSize: fontSize, rowHeight: rowHeight, padX: padX, padY: padY)
        if let frame = placeHorizontal(width: m.width, height: m.height, dotClearance: 5, pointerClearance: nil)
            ?? placeVertical(width: m.width, height: m.height, dotClearance: 5) {
            return TooltipLayout(frame: frame, fontSize: fontSize, rowHeight: rowHeight, padX: padX, padY: padY,
                                 swatchSpace: m.swatchSpace, swatchSize: m.swatchSize)
        }
    }

    // Safety fallback: clamp to the wider side of the scrub dots so the box never covers a dot.
    let smallest = measure(fontSize: 7.5, rowHeight: 11, padX: 6, padY: 5)
    let rightStart = (avoid?.upperBound ?? x) + 5
    let leftEnd = (avoid?.lowerBound ?? x) - 5
    let rightSpace = max(0, rect.maxX - rightStart)
    let leftSpace = max(0, leftEnd - rect.minX)
    let yFallback = defaultY(height: smallest.height)
    let frame: NSRect
    if rightSpace >= leftSpace, rightSpace >= 40 {
        frame = NSRect(x: rightStart, y: yFallback, width: min(smallest.width, rightSpace), height: smallest.height)
    } else if leftSpace >= 40 {
        let width = min(smallest.width, leftSpace)
        frame = NSRect(x: leftEnd - width, y: yFallback, width: width, height: smallest.height)
    } else {
        let originX = max(rect.minX, min(rect.maxX - smallest.width, x - smallest.width / 2))
        frame = NSRect(x: originX, y: yFallback, width: min(smallest.width, rect.width), height: smallest.height)
    }
    return TooltipLayout(frame: frame, fontSize: 7.5, rowHeight: 11, padX: 6, padY: 5,
                         swatchSpace: smallest.swatchSpace, swatchSize: smallest.swatchSize)
}

/// The frame a chart tooltip occupies beside the pointer line at `x`, staying clear of `avoid` (such as scrub dots
/// offset slightly from `x`) and flipping to the left near the chart's right edge. Flipped coordinates.
func chartTooltipFrame(_ lines: [TooltipLine], at x: CGFloat, avoiding avoid: ClosedRange<CGFloat>? = nil,
                       avoidingY avoidY: ClosedRange<CGFloat>? = nil, in rect: NSRect) -> NSRect {
    chartTooltipLayout(lines, at: x, avoiding: avoid, avoidingY: avoidY, in: rect).frame
}

/// Draws a scrub tooltip beside the pointer line at `x`, flipping to the left near the chart's right edge.
/// The first line is the bold heading. Flipped coordinates.
func drawChartTooltip(_ lines: [TooltipLine], at x: CGFloat, avoiding avoid: ClosedRange<CGFloat>? = nil,
                      avoidingY avoidY: ClosedRange<CGFloat>? = nil, in rect: NSRect, palette: DocksidePalette) {
    let layout = chartTooltipLayout(lines, at: x, avoiding: avoid, avoidingY: avoidY, in: rect)
    let font = NSFont.systemFont(ofSize: layout.fontSize)
    let boldFont = NSFont.systemFont(ofSize: layout.fontSize, weight: .bold)
    let tip = layout.frame
    let path = NSBezierPath(roundedRect: tip, xRadius: 8, yRadius: 8)
    palette.plate.setFill()
    path.fill()
    palette.border.withAlphaComponent(0.5).setStroke()
    path.lineWidth = 0.75
    path.stroke()
    for (index, row) in lines.enumerated() {
        let centerY = tip.minY + layout.padY + layout.rowHeight / 2 + CGFloat(index) * layout.rowHeight
        var cursor = tip.minX + layout.padX
        if let swatch = row.color {
            swatch.setFill()
            NSBezierPath(roundedRect: NSRect(x: cursor, y: centerY - layout.swatchSize / 2,
                                             width: layout.swatchSize, height: layout.swatchSize),
                         xRadius: 2, yRadius: 2).fill()
            cursor += layout.swatchSpace
        }
        let rowFont = index == 0 ? boldFont : font
        let headWidth = ceil(textSize(row.label, font: rowFont).width)
        let textHeight = ceil(rowFont.ascender - rowFont.descender)
        let maxHeadWidth = max(0, tip.maxX - cursor - layout.padX)
        drawText(row.label, in: NSRect(x: cursor, y: centerY - textHeight / 2,
                                       width: min(headWidth + 2, maxHeadWidth), height: textHeight),
                 font: rowFont, color: index == 0 ? palette.primary : palette.secondary)
        if let value = row.value {
            let valueHeight = ceil(boldFont.ascender - boldFont.descender)
            let valueWidth = max(0, tip.maxX - (cursor + headWidth + 4) - layout.padX + 2)
            drawText(value, in: NSRect(x: cursor + headWidth + 4, y: centerY - valueHeight / 2,
                                       width: valueWidth, height: valueHeight),
                     font: boldFont, color: palette.primary)
        }
    }
}
