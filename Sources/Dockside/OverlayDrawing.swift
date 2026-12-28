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

    struct SegmentLayout {
        var left: Int
        var right: Int
        var activeLeft: Int
        var activeRight: Int
        var shiftPx: Int = 0
        var collapsed: Bool
        var openLeft: Bool
        var openRight: Bool
    }

    // Pass 1: Preallocate integer device-pixel columns from each segment's actual drawn extent, keeping
    // clipping (`left`/`right`) separate from rigid translation (`shiftPx`) so neighboring runs reserve
    // distinct columns with a 1-pixel break and crowded right-edge groups shift cleanly left without
    // clipping or erasing any reading.
    var layouts: [SegmentLayout] = segments.enumerated().map { number, info in
        let first = info.readings[0], newest = info.readings[info.readings.count - 1]
        let previous = number > 0 ? segments[number - 1].readings : nil
        let next = number + 1 < segments.count ? segments[number + 1].readings : nil
        let openLeft = info.leftGapAge == nil && previous == nil
        let openRight = info.rightGapAge == nil && next == nil
        let activeLeft = min(plotRightPx - 1, max(plotLeftPx, Int(floor(xForAge(first.age) * deviceScale))))
        let activeRight = min(plotRightPx, max(activeLeft + 1, Int(floor(xForAge(newest.age) * deviceScale)) + 1))

        let natLeft: Int
        if let leftGap = info.leftGapAge {
            natLeft = max(plotLeftPx, Int(floor(xForAge(leftGap) * deviceScale)) + 1)
        } else if let prevNewest = previous?.last {
            let midX = xForAge((prevNewest.age + first.age) / 2)
            natLeft = max(plotLeftPx, Int(floor(midX * deviceScale)) + 1)
        } else {
            natLeft = plotLeftPx
        }

        let natRight: Int
        if let rightGap = info.rightGapAge {
            natRight = min(plotRightPx, Int(floor(xForAge(rightGap) * deviceScale)))
        } else if let nextFirst = next?.first {
            let midX = xForAge((newest.age + nextFirst.age) / 2)
            natRight = min(plotRightPx, Int(floor(midX * deviceScale)))
        } else {
            natRight = plotRightPx
        }

        let holdLeft = number == 0 && info.leftGapAge == nil && first.age >= window - openSlack
        let drawnLeft = holdLeft ? plotLeftPx
            : max(natLeft, Int(floor(xForAge(min(window, first.age + baseRamp)) * deviceScale)))
        let drawnRight = min(natRight, Int(ceil(xForAge(max(0, newest.age - baseRamp)) * deviceScale)))
        let clampedLeft = min(drawnLeft, activeLeft)
        let clampedRight = max(drawnRight, activeRight)
        let segLeft = max(natLeft, clampedLeft)
        let segRight = min(natRight, clampedRight)

        if segRight > segLeft + 1 || (segRight > segLeft && segLeft <= activeLeft && segRight >= activeRight) {
            let collapsed = segRight - segLeft <= 1
            return SegmentLayout(left: segLeft, right: segRight, activeLeft: activeLeft, activeRight: activeRight,
                                 collapsed: collapsed, openLeft: openLeft, openRight: openRight)
        }
        let activeX = xForAge(info.readings[info.readings.count / 2].age)
        let col = min(plotRightPx - 1, max(plotLeftPx, Int(floor(activeX * deviceScale))))
        return SegmentLayout(left: col, right: col + 1, activeLeft: col, activeRight: col + 1,
                             collapsed: true, openLeft: openLeft, openRight: openRight)
    }

    // Forward pass: guarantee at least one empty device-pixel column between adjacent segments.
    // Trim unused left ramp space when it does not touch active readings; otherwise shift rigidly.
    if layouts.count > 1 {
        for index in 1..<layouts.count {
            let minLeft = layouts[index - 1].right + 1
            if layouts[index].left < minLeft {
                let needed = minLeft - layouts[index].left
                if !layouts[index].collapsed,
                   minLeft <= layouts[index].activeLeft + layouts[index].shiftPx,
                   layouts[index].right > minLeft {
                    layouts[index].left = minLeft
                } else {
                    layouts[index].left += needed
                    layouts[index].right += needed
                    layouts[index].shiftPx += needed
                }
            }
        }
    }

    // Backward pass: if crowded segments pushed past the right plot edge, trim unused right ramp space
    // or shift the crowded group rigidly left so every reading stays inside its clip.
    if let lastIndex = layouts.indices.last, layouts[lastIndex].right > plotRightPx {
        let over = layouts[lastIndex].right - plotRightPx
        if !layouts[lastIndex].collapsed,
           layouts[lastIndex].activeRight + layouts[lastIndex].shiftPx <= plotRightPx,
           plotRightPx > layouts[lastIndex].left {
            layouts[lastIndex].right = plotRightPx
        } else {
            let shift = min(over, max(0, layouts[lastIndex].left - plotLeftPx))
            layouts[lastIndex].left -= shift
            layouts[lastIndex].right -= shift
            layouts[lastIndex].shiftPx -= shift
            if layouts[lastIndex].right > plotRightPx {
                layouts[lastIndex].right = plotRightPx
                layouts[lastIndex].left = max(plotLeftPx, plotRightPx - 1)
                layouts[lastIndex].collapsed = true
            }
        }
        for index in stride(from: lastIndex - 1, through: 0, by: -1) {
            let limit = layouts[index + 1].left - 1
            if layouts[index].right > limit {
                if !layouts[index].collapsed,
                   layouts[index].activeRight + layouts[index].shiftPx <= limit,
                   limit > layouts[index].left {
                    layouts[index].right = limit
                } else {
                    let needed = layouts[index].right - limit
                    let shift = min(needed, max(0, layouts[index].left - plotLeftPx))
                    layouts[index].left -= shift
                    layouts[index].right -= shift
                    layouts[index].shiftPx -= shift
                    if layouts[index].right > limit {
                        layouts[index].right = max(plotLeftPx + 1, limit)
                        layouts[index].left = max(plotLeftPx, layouts[index].right - 1)
                        layouts[index].collapsed = true
                    }
                }
            }
        }
    }

    for (number, info) in segments.enumerated() {
        var segment = info.readings
        let first = info.readings[0], newest = info.readings[info.readings.count - 1]
        let previous = number > 0 ? segments[number - 1].readings : nil
        let next = number + 1 < segments.count ? segments[number + 1].readings : nil
        let layout = layouts[number]

        if layout.collapsed || layout.right - layout.left <= 1 {
            let colLeft = CGFloat(layout.left) / deviceScale
            let colWidth = 1 / deviceScale
            // Preserve true paired reading heights: never mix one reading's amber height with another's total.
            let peakTotal = info.readings.map(\.value.total).max() ?? 0
            let maxPrefill = info.readings.map(\.value.prefillImpact).max() ?? 0
            let maxDecode = info.readings.map(\.value.decode).max() ?? 0
            let minBar: CGFloat = 1.65
            let totalTop = base - min(1, max(0, peakTotal / top)) * rect.height
            ctx.saveGState()
            ctx.clip(to: CGRect(x: colLeft, y: clipTop, width: colWidth, height: clipBottom - clipTop))
            if maxPrefill > 0 && maxDecode > 0 {
                let bestMixed = info.readings.filter { $0.value.prefillImpact > 0 && $0.value.decode > 0 }
                    .max(by: { $0.value.total < $1.value.total })?.value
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
                    // Heterogeneous readings collapsed to one column: draw each at its own true height (taller in
                    // back, shorter in front from base) with guaranteed visibility and zero artificial sum.
                    let amberH = max(minBar, min(1, max(0, maxPrefill / top)) * rect.height)
                    let greenH = max(minBar, min(1, max(0, maxDecode / top)) * rect.height)
                    if maxPrefill > maxDecode {
                        let backTop = max(clipTop, base - max(amberH, 2 * minBar))
                        let frontH = min(greenH, max(minBar, base - backTop - minBar))
                        let frontTop = base - frontH
                        ctx.setFillColor(palette.amber.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: backTop, width: colWidth, height: max(0, base - backTop)))
                        ctx.setFillColor(palette.spark.cgColor)
                        ctx.fill(CGRect(x: colLeft, y: frontTop, width: colWidth, height: max(0, base - frontTop)))
                    } else if maxDecode > maxPrefill {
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
            continue
        }

        let deltaX = CGFloat(layout.shiftPx) / deviceScale
        let segClipLeft = (layout.openLeft && layout.shiftPx == 0) ? rect.minX - 4 : CGFloat(layout.left) / deviceScale
        let segClipRight = (layout.openRight && layout.shiftPx == 0) ? rect.maxX + 4 : CGFloat(layout.right) / deviceScale

        // Sharp edges to zero against a break. Drawing only: figures and scrub never see these points.
        if first.age < window {
            // Readings older than the window are not kept, so its oldest run was already going: hold it to the edge.
            if number == 0, info.leftGapAge == nil, first.age >= window - openSlack {
                segment.insert((window, first.value), at: 0)
            } else {
                let segGap = previous?.last.map { $0.age - first.age } ?? .infinity
                let explicitGap = info.leftGapAge.map { max(0, $0 - first.age) } ?? .infinity
                let clipLimit = (info.leftGapAge != nil || previous != nil)
                    ? max(0, ageForX(segClipLeft - deltaX) - first.age) : .infinity
                let ramp = min(baseRamp, window - first.age, segGap * 0.35, explicitGap, clipLimit)
                if ramp > 0 { segment.insert((first.age + ramp, SparkPoint(decode: 0)), at: 0) }
            }
        }
        let liveCutoff = SparkStatus.speedSampleAge.upperBound
        if next != nil || info.rightGapAge != nil || !live || newest.age > liveCutoff {
            let segGap = next?.first.map { newest.age - $0.age } ?? .infinity
            let explicitGap = info.rightGapAge.map { max(0, newest.age - $0) } ?? .infinity
            let clipLimit = (info.rightGapAge != nil || next != nil)
                ? max(0, newest.age - ageForX(segClipRight - deltaX)) : .infinity
            let ramp = min(baseRamp, newest.age, segGap * 0.35, explicitGap, clipLimit)
            if ramp > 0 { segment.append((newest.age - ramp, SparkPoint(decode: 0))) }
        }
        func point(_ age: TimeInterval, _ value: Double) -> CGPoint {
            CGPoint(x: xForAge(age) + deltaX, y: base - min(1, max(0, value / top)) * rect.height)
        }
        let lower = segment.map { point($0.age, $0.value.prefillImpact) }
        let upper = segment.map { point($0.age, $0.value.total) }
        ctx.saveGState()
        // Vertical clip stops at `base` so horizontal ramp tails never paint below the plot baseline.
        ctx.clip(to: CGRect(x: segClipLeft, y: clipTop, width: segClipRight - segClipLeft, height: clipBottom - clipTop))
        // Reachable when an isolated live or edge reading sits within a device pixel of an explicit gap.
        if segment.count == 1 {
            if segment[0].value.prefillImpact > 0 { fillChartDot(ctx, at: lower[0], color: palette.amber) }
            if segment[0].value.decode > 0 { fillChartDot(ctx, at: upper[0], color: palette.spark) }
            ctx.restoreGState()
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

        func clipInternal(_ run: ClosedRange<Int>, points: [CGPoint], _ draw: () -> Void) {
            guard run.lowerBound > 0 || run.upperBound < last else {
                draw()
                return
            }
            // Snap internal layer boundaries inward to integer device pixels and intersect with the outer
            // segment clip BEFORE testing for collapse, so a final transition right against `segClipRight`
            // reserves a visible device-pixel column strictly inside the segment instead of clipping empty.
            let rawLeft = run.lowerBound > 0 ? ceil(points[run.lowerBound].x * deviceScale) / deviceScale : segClipLeft
            let rawRight = run.upperBound < last ? floor(points[run.upperBound].x * deviceScale) / deviceScale : segClipRight
            let effLeft = max(segClipLeft, rawLeft)
            let effRight = min(segClipRight, rawRight)
            let clipLeft: CGFloat
            let clipRight: CGFloat
            if effRight > effLeft {
                clipLeft = effLeft
                clipRight = effRight
            } else {
                let activeX = points[(run.lowerBound + run.upperBound) / 2].x
                let rawCol = floor(activeX * deviceScale) / deviceScale
                let maxColLeft = max(segClipLeft, segClipRight - 1 / deviceScale)
                clipLeft = min(maxColLeft, max(segClipLeft, rawCol))
                clipRight = clipLeft + 1 / deviceScale
            }
            ctx.saveGState()
            ctx.clip(to: CGRect(x: clipLeft, y: clipTop, width: clipRight - clipLeft, height: clipBottom - clipTop))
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
            let path = CGMutablePath()
            path.move(to: stroke.points[stroke.run.lowerBound])
            for index in (stroke.run.lowerBound + 1)...stroke.run.upperBound {
                addSmoothCurve(path, from: stroke.points[index - 1], to: stroke.points[index])
            }
            clipInternal(stroke.run, points: stroke.points) {
                strokeChartLine(ctx, path, color: stroke.color, cap: .butt)
            }
        }
        ctx.restoreGState()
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
