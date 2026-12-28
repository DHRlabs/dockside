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

/// One contiguous run of valid Spark samples inside the chart window, together with the nearest explicit gap
/// (`nil` or invalid sample) inside the window on either side of the run.
private struct SparkSegment {
    var readings: [(age: TimeInterval, value: SparkPoint)]
    var leftGapAge: TimeInterval?
    var rightGapAge: TimeInterval?
}

private func sparkSegments(_ samples: [SparkSample], now: Date, window: TimeInterval,
                           gapAfter: TimeInterval?) -> [SparkSegment] {
    var segments: [SparkSegment] = []
    var run: [(age: TimeInterval, value: SparkPoint)] = []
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
        guard let value = sample.value, value.total.isFinite else {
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

/// The Spark chart: the estimated prefill impact rests on zero in amber, with decode speed stacked on top of it.
/// `live` is whether Spark has live chart activity right now, so the newest run stays open at `now`.
func drawSparkStackChart(_ samples: [SparkSample], now: Date, top: Double, in rect: NSRect, decodeFill: CGFloat,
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

    func drawCollapsedColumn(_ col: Int, readings: [SparkPoint]) {
        let colLeft = CGFloat(col) / deviceScale
        let colWidth = 1 / deviceScale
        // Preserve true paired reading heights: never mix one reading's amber height with another's total.
        let peakTotal = readings.map(\.total).max() ?? 0
        let maxPrefill = readings.map(\.prefillImpact).max() ?? 0
        let maxDecode = readings.map(\.decode).max() ?? 0
        let minBar: CGFloat = 1.65
        let totalTop = base - min(1, max(0, peakTotal / top)) * rect.height
        ctx.saveGState()
        ctx.clip(to: CGRect(x: colLeft, y: clipTop, width: colWidth, height: clipBottom - clipTop))
        if maxPrefill > 0 && maxDecode > 0 {
            let bestMixed = readings.filter { $0.prefillImpact > 0 && $0.decode > 0 }
                .max(by: { $0.total < $1.total })
            if let paired = bestMixed, paired.total >= peakTotal - 0.001 {
                // Genuine mixed reading achieves the peak: stack green above amber using adjusted amber top.
                let amberRawTop = base - min(1, max(0, paired.prefillImpact / top)) * rect.height
                let amberTop = max(clipTop + minBar, min(amberRawTop, base - minBar))
                let greenTop = max(clipTop, min(base - min(1, max(0, paired.total / top)) * rect.height, amberTop - minBar))
                ctx.setFillColor(palette.amber.cgColor)
                ctx.fill(CGRect(x: colLeft, y: amberTop, width: colWidth, height: max(0, base - amberTop)))
                ctx.setFillColor(palette.spark.cgColor)
                ctx.fill(CGRect(x: colLeft, y: greenTop, width: colWidth, height: max(0, amberTop - greenTop)))
            } else {
                // Heterogeneous readings in one column: keep C2 layering truthful without inventing a sum.
                let pureDecodeMax = readings.filter { $0.prefillImpact == 0 && $0.decode > 0 }.map(\.decode).max() ?? 0
                if let mixed = bestMixed, mixed.decode > pureDecodeMax {
                    // Preserve the mixed reading's real lower/upper interval [prefillImpact, total] over the
                    // taller pure-prefill column so amber stays anchored on zero and green stays in its true band.
                    let peakAmberTop = max(clipTop, min(base - 2 * minBar, base - min(1, max(0, maxPrefill / top)) * rect.height))
                    let mixAmberRawTop = base - min(1, max(0, mixed.prefillImpact / top)) * rect.height
                    let mixAmberTop = max(clipTop + minBar, min(mixAmberRawTop, base - minBar))
                    let mixGreenTop = max(clipTop, min(base - min(1, max(0, mixed.total / top)) * rect.height, mixAmberTop - minBar))
                    ctx.setFillColor(palette.amber.cgColor)
                    ctx.fill(CGRect(x: colLeft, y: peakAmberTop, width: colWidth, height: max(0, base - peakAmberTop)))
                    ctx.setFillColor(palette.spark.cgColor)
                    ctx.fill(CGRect(x: colLeft, y: mixGreenTop, width: colWidth, height: max(0, mixAmberTop - mixGreenTop)))
                } else {
                    // Pure prefill + pure decode in one column: draw each at its own true height (taller in
                    // back, shorter in front from base) with guaranteed visibility and zero artificial sum.
                    let decodePeak = max(pureDecodeMax, maxDecode)
                    let amberH = max(minBar, min(1, max(0, maxPrefill / top)) * rect.height)
                    let greenH = max(minBar, min(1, max(0, decodePeak / top)) * rect.height)
                    if maxPrefill > decodePeak {
                        let backTop = max(clipTop, base - max(amberH, 2 * minBar))
                        let frontH = min(greenH, max(minBar, base - backTop - minBar))
                        let frontTop = base - frontH
                        ctx.setFillColor(palette.amber.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: backTop, width: colWidth, height: max(0, base - backTop)))
                        ctx.setFillColor(palette.spark.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: frontTop, width: colWidth, height: max(0, base - frontTop)))
                    } else if decodePeak > maxPrefill {
                        let backTop = max(clipTop, base - max(greenH, 2 * minBar))
                        let frontH = min(amberH, max(minBar, base - backTop - minBar))
                        let frontTop = base - frontH
                        ctx.setFillColor(palette.spark.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: backTop, width: colWidth, height: max(0, base - backTop)))
                        ctx.setFillColor(palette.amber.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: frontTop, width: colWidth, height: max(0, base - frontTop)))
                    } else {
                        let totalH = max(2 * minBar, amberH)
                        let backTop = max(clipTop, base - totalH)
                        let midTop = base - max(minBar, (base - backTop) / 2)
                        ctx.setFillColor(palette.spark.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: backTop, width: colWidth, height: max(0, midTop - backTop)))
                        ctx.setFillColor(palette.amber.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: midTop, width: colWidth, height: max(0, base - midTop)))
                    }
                }
            }
        } else if maxPrefill > 0 {
            let y = max(clipTop, min(base - minBar, totalTop))
            ctx.setFillColor(palette.amber.cgColor)
            ctx.fill(CGRect(x: colLeft, y: y, width: colWidth, height: max(0, base - y)))
        } else if maxDecode > 0 {
            let y = max(clipTop, min(base - minBar, totalTop))
            ctx.setFillColor(palette.spark.cgColor)
            ctx.fill(CGRect(x: colLeft, y: y, width: colWidth, height: max(0, base - y)))
        }
        ctx.restoreGState()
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

    var collapsedColumns: [Int: [SparkPoint]] = [:]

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
                if ramp > 0 { segment.insert((first.age + ramp, SparkPoint(decode: 0)), at: 0) }
            }
        }
        let liveCutoff = SparkStatus.speedSampleAge.upperBound
        if next != nil || info.rightGapAge != nil || !live || newest.age > liveCutoff {
            let segGap = next?.first.map { newest.age - $0.age } ?? .infinity
            let explicitGap = info.rightGapAge.map { max(0, newest.age - $0) } ?? .infinity
            let clipLimit = (info.rightGapAge != nil || next != nil)
                ? max(0, newest.age - ageForX(segClipRight)) : .infinity
            let ramp = min(baseRamp, newest.age, segGap * 0.35, explicitGap, clipLimit)
            if ramp > 0 { segment.append((newest.age - ramp, SparkPoint(decode: 0))) }
        }
        func point(_ age: TimeInterval, _ value: Double) -> CGPoint {
            CGPoint(x: xForAge(age), y: base - min(1, max(0, value / top)) * rect.height)
        }
        let lower = segment.map { point($0.age, $0.value.prefillImpact) }
        let upper = segment.map { point($0.age, $0.value.total) }
        // If the entire segment's geometry spans less than one device pixel, render at its true column(s).
        if segment.count == 1 || (upper[segment.count - 1].x - upper[0].x) < 1.0 / deviceScale {
            for reading in info.readings {
                let col = pixelColumn(forAge: reading.age)
                if !sharedColumns.contains(col) {
                    collapsedColumns[col, default: []].append(reading.value)
                }
            }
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
        func continuousClip(for run: ClosedRange<Int>, points: [CGPoint]) -> CGRect? {
            guard run.lowerBound > 0 || run.upperBound < last else {
                return CGRect(x: segClipLeft, y: clipTop, width: segClipRight - segClipLeft, height: clipBottom - clipTop)
            }
            let rawLeft = run.lowerBound > 0 ? ceil(points[run.lowerBound].x * deviceScale) / deviceScale : segClipLeft
            let rawRight = run.upperBound < last ? floor(points[run.upperBound].x * deviceScale) / deviceScale : segClipRight
            let effLeft = max(segClipLeft, rawLeft)
            let effRight = min(segClipRight, rawRight)
            let inkLeft = max(effLeft, points[run.lowerBound].x)
            let inkRight = min(effRight, points[run.upperBound].x)
            guard effRight > effLeft, inkRight - inkLeft >= 1.0 / deviceScale else { return nil }
            return CGRect(x: effLeft, y: clipTop, width: effRight - effLeft, height: clipBottom - clipTop)
        }

        let amberRuns = activeRuns { $0.prefillImpact > 0 }
        let greenRuns = activeRuns { $0.decode > 0 }

        // Identify every column inside this segment that needs single-owner column aggregation instead of
        // overlapping continuous curves/strokes:
        // 1) any column containing a collapsed internal run (< 1 device pixel of curve ink),
        // 2) any column holding multiple readings with conflicting active-layer signatures,
        // 3) any column inside a dense layer oscillation whose peak-to-peak width is narrower than a stroke (< 2pt).
        var overrideCols = Set<Int>()
        for run in amberRuns where continuousClip(for: run, points: lower) == nil {
            for index in run where segment[index].value.prefillImpact > 0 {
                let col = pixelColumn(forAge: segment[index].age)
                if !sharedColumns.contains(col) {
                    overrideCols.insert(min(bound.right - 1, max(bound.left, col)))
                }
            }
        }
        for run in greenRuns where continuousClip(for: run, points: upper) == nil {
            for index in run where segment[index].value.decode > 0 {
                let col = pixelColumn(forAge: segment[index].age)
                if !sharedColumns.contains(col) {
                    overrideCols.insert(min(bound.right - 1, max(bound.left, col)))
                }
            }
        }
        let shiftThreshold = max(0.001, top * 0.05)
        var colFirst: [Int: SparkPoint] = [:]
        for reading in info.readings {
            let col = pixelColumn(forAge: reading.age)
            guard !sharedColumns.contains(col), col >= bound.left, col < bound.right else { continue }
            if let existing = colFirst[col] {
                let flip = (existing.decode > 0) != (reading.value.decode > 0)
                    || (existing.prefillImpact > 0) != (reading.value.prefillImpact > 0)
                let shift = abs(existing.prefillImpact - reading.value.prefillImpact) > shiftThreshold
                    || abs(existing.decode - reading.value.decode) > shiftThreshold
                if flip || shift { overrideCols.insert(col) }
            } else {
                colFirst[col] = reading.value
            }
        }
        if info.readings.count >= 3 {
            struct BoundaryChange {
                var index: Int
                var flip: Bool
                var dAmber: Double
                var dDecode: Double
            }
            var changes: [BoundaryChange] = []
            for idx in 1..<info.readings.count {
                let a = info.readings[idx - 1].value, b = info.readings[idx].value
                let flip = (a.decode > 0) != (b.decode > 0) || (a.prefillImpact > 0) != (b.prefillImpact > 0)
                let dAmber = b.prefillImpact - a.prefillImpact
                let dDecode = b.decode - a.decode
                if flip || abs(dAmber) > shiftThreshold || abs(dDecode) > shiftThreshold {
                    changes.append(BoundaryChange(index: idx, flip: flip, dAmber: dAmber, dDecode: dDecode))
                }
            }
            if changes.count >= 2 {
                for j in 1..<changes.count {
                    let c0 = changes[j - 1], c1 = changes[j]
                    let reverses = (c0.dAmber * c1.dAmber < 0) || (c0.dDecode * c1.dDecode < 0)
                    if (c0.flip || c1.flip || reverses),
                       xForAge(info.readings[c1.index].age) - xForAge(info.readings[c0.index - 1].age) < 2.0 {
                        for idx in (c0.index - 1)...c1.index {
                            let col = pixelColumn(forAge: info.readings[idx].age)
                            if !sharedColumns.contains(col), col >= bound.left, col < bound.right {
                                overrideCols.insert(col)
                            }
                        }
                    }
                }
            }
        }

        // Hand every reading in an override column to column aggregation so each column has exactly one owner.
        if !overrideCols.isEmpty {
            for reading in info.readings {
                let col = pixelColumn(forAge: reading.age)
                if overrideCols.contains(col) {
                    collapsedColumns[col, default: []].append(reading.value)
                }
            }
        }

        // Build maximal contiguous non-override clip rects so continuous curves and strokes never touch overrideCols.
        var nonOverrideRects: [CGRect] = []
        var runStart: Int?
        for col in bound.left..<bound.right {
            if !overrideCols.contains(col) {
                if runStart == nil { runStart = col }
            } else if let start = runStart {
                let l = (start == bound.left && bound.openLeft) ? rect.minX - 4 : CGFloat(start) / deviceScale
                nonOverrideRects.append(CGRect(x: l, y: clipTop, width: CGFloat(col) / deviceScale - l, height: clipBottom - clipTop))
                runStart = nil
            }
        }
        if let start = runStart {
            let l = (start == bound.left && bound.openLeft) ? rect.minX - 4 : CGFloat(start) / deviceScale
            let r = bound.openRight ? rect.maxX + 4 : CGFloat(bound.right) / deviceScale
            nonOverrideRects.append(CGRect(x: l, y: clipTop, width: r - l, height: clipBottom - clipTop))
        }
        guard !nonOverrideRects.isEmpty else { continue }

        ctx.saveGState()
        // Vertical clip stops at `base` so horizontal ramp tails never paint below the plot baseline.
        ctx.clip(to: nonOverrideRects)

        for run in amberRuns {
            guard let clipRect = continuousClip(for: run, points: lower) else { continue }
            let amber = CGMutablePath()
            amber.move(to: CGPoint(x: lower[run.lowerBound].x, y: base))
            amber.addLine(to: lower[run.lowerBound])
            for index in (run.lowerBound + 1)...run.upperBound {
                addSmoothCurve(amber, from: lower[index - 1], to: lower[index])
            }
            amber.addLine(to: CGPoint(x: lower[run.upperBound].x, y: base))
            amber.closeSubpath()
            ctx.saveGState()
            ctx.clip(to: clipRect)
            ctx.addPath(amber)
            ctx.setFillColor(palette.amber.withAlphaComponent(0.44).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Bounded by both curves, so the two fills never overlap.
        for run in greenRuns {
            guard let clipRect = continuousClip(for: run, points: upper) else { continue }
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
            ctx.saveGState()
            ctx.clip(to: clipRect)
            ctx.addPath(green)
            ctx.setFillColor(palette.spark.withAlphaComponent(decodeFill).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Each line runs only over stretches where its own layer has height. Butt caps and pixel-snapped clipping at
        // internal transition boundaries keep steep strokes from bleeding into adjacent clean or prefill-only intervals.
        // Stroke wider runs before narrower isolated runs so a narrow decode or mixed peak stays visible on top of its
        // surrounding stroke; on equal span, amber stays last so a tiny impact remains visible below the decode line.
        struct StrokeRun {
            var run: ClosedRange<Int>
            var points: [CGPoint]
            var color: NSColor
            var isAmber: Bool
            var spanKey: Int { Int(((points[run.upperBound].x - points[run.lowerBound].x) * 1000).rounded()) }
        }
        let allStrokes = (
            greenRuns.map { StrokeRun(run: $0, points: upper, color: palette.spark, isAmber: false) }
            + amberRuns.map { StrokeRun(run: $0, points: lower, color: palette.amber, isAmber: true) }
        ).sorted { left, right in
            if left.spanKey != right.spanKey { return left.spanKey > right.spanKey }
            return !left.isAmber && right.isAmber
        }
        for stroke in allStrokes {
            guard let clipRect = continuousClip(for: stroke.run, points: stroke.points) else { continue }
            let path = CGMutablePath()
            path.move(to: stroke.points[stroke.run.lowerBound])
            for index in (stroke.run.lowerBound + 1)...stroke.run.upperBound {
                addSmoothCurve(path, from: stroke.points[index - 1], to: stroke.points[index])
            }
            ctx.saveGState()
            ctx.clip(to: clipRect)
            strokeChartLine(ctx, path, color: stroke.color, cap: .butt)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    for col in collapsedColumns.keys.sorted() {
        drawCollapsedColumn(col, readings: collapsedColumns[col]!)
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
