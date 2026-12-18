import AppKit

/// Click-to-zoom for the System Stats overlay: a tile opens a split-telemetry view with a 60-second chart and
/// summary strip on the left and a breakdown of the real readings Dockside takes on the right. The overlay is
/// 520 points wide in both views and keeps one height, so the panel itself never changes.
extension StatsOverlayView {
    static let panelWidth: CGFloat = 520
    static let zoomPad: CGFloat = 12
    static let zoomLeft: CGFloat = 296
    static let zoomColumnGap: CGFloat = 12
    static let zoomBodyTop: CGFloat = 46
    /// Space under the body for the footer line.
    static let zoomBottom: CGFloat = 36
    /// The body height the zoom needs at least: the 188-point chart and 44-point summary strip with their gaps.
    static let zoomMinBody: CGFloat = 240
    static let zoomMinHeight: CGFloat = zoomBodyTop + zoomMinBody + zoomBottom
    static let zoomChartMinHeight: CGFloat = 188
    /// The footer note: System Stats polls every 2 seconds.
    static let samplingNote = "One reading every 2 s"

    // MARK: Zoom state

    func zoomTo(_ metric: SystemStatsView.Metric, from origin: NSRect? = nil) {
        guard zoom != metric, tiles.contains(where: { $0.metric == metric }) else { return }
        let leaving = zoom
        transition.run(zoomingIn: true, origin: { [self] in origin ?? tileRect(for: metric, leaving: leaving) }, change: {
            if zoomCanvas == nil { zoomCanvas = zoom == nil ? preferredSize : frame.size }
            zoom = metric
            resetPointer()
            resize()
            onZoomChange?()
        })
    }

    func exitZoom() {
        guard let leaving = zoom else { return }
        transition.run(zoomingIn: false, origin: { [self] in tileRect(for: leaving, leaving: nil) }, change: {
            zoom = nil
            zoomCanvas = nil
            resetPointer()
            resize()
            onZoomChange?()
        })
    }

    /// Leaves the zoom without telling the owner or animating; used while the overlay hides.
    func resetZoom() {
        transition.cancel()
        guard zoom != nil else { return }
        zoom = nil
        zoomCanvas = nil
        resetPointer()
        resize()
    }

    /// The overview tile for `metric`, read while the card shows the overview.
    private func tileRect(for metric: SystemStatsView.Metric, leaving: SystemStatsView.Metric?) -> NSRect? {
        guard zoom == nil, leaving == nil, let index = tiles.firstIndex(where: { $0.metric == metric }) else { return nil }
        return tileRect(at: index)
    }

    private func resetPointer() {
        hoverMetric = nil
        hoverBack = false
        scrub = nil
    }

    private func resize() {
        let size = preferredSize
        if frame.size != size { setFrameSize(size) }
        needsDisplay = true
    }

    /// Body height the canvas gives the zoom, between the header and the footer.
    private var zoomBodyHeight: CGFloat { max(Self.zoomMinBody, bounds.height - Self.zoomBodyTop - Self.zoomBottom) }

    var backRect: NSRect {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        return NSRect(x: pad, y: 10, width: ceil(textSize("← All stats", font: font).width) + 22, height: 24)
    }

    /// The chart takes the height the body has beyond the summary strip, so the strip sits at the body's bottom.
    var chartRect: NSRect {
        NSRect(x: pad, y: Self.zoomBodyTop, width: Self.zoomLeft,
               height: Self.zoomChartMinHeight + zoomBodyHeight - Self.zoomMinBody)
    }

    // MARK: Pointer

    func pointerMoved(to point: NSPoint?) {
        let before = (hoverMetric, hoverBack, scrub)
        defer {
            if before.0 != hoverMetric || before.1 != hoverBack || before.2 != scrub { needsDisplay = true }
            (hoverMetric != nil || hoverBack ? NSCursor.pointingHand : NSCursor.arrow).set()
        }
        hoverMetric = nil
        hoverBack = false
        scrub = nil
        guard let point else { return }
        if zoom != nil {
            if backRect.contains(point) { hoverBack = true }
            else if chartRect.contains(point) { scrub = point }
            return
        }
        hoverMetric = tiles.indices.first { tileRect(at: $0).contains(point) }.map { tiles[$0].metric }
    }

    /// A click at `point`: a tile zooms in; "← All stats" zooms out.
    func click(at point: NSPoint) {
        if zoom != nil {
            if backRect.contains(point) { exitZoom() }
            return
        }
        if let index = tiles.indices.first(where: { tileRect(at: $0).contains(point) }) {
            zoomTo(tiles[index].metric, from: tileRect(at: index))
        }
    }

    // MARK: Drawing

    private func line(_ text: String, x: CGFloat, centerY: CGFloat, width: CGFloat, font: NSFont, color: NSColor,
                      alignment: NSTextAlignment = .left) {
        let height = ceil(font.ascender - font.descender)
        drawText(text, in: NSRect(x: x, y: centerY - height / 2, width: width, height: height), font: font, color: color,
                 alignment: alignment)
    }

    private func stroke(_ from: NSPoint, _ to: NSPoint, color: NSColor, width: CGFloat, dash: [CGFloat] = []) {
        let path = NSBezierPath()
        path.move(to: from)
        path.line(to: to)
        path.lineWidth = width
        if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
        color.setStroke()
        path.stroke()
    }

    private func cap(_ text: String, trailing: String? = nil, x: CGFloat, y: CGFloat, width: CGFloat, palette: DocksidePalette) {
        NSAttributedString(string: text.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: palette.tertiary, .kern: 0.6])
            .draw(at: NSPoint(x: x, y: y))
        if let trailing {
            line(trailing, x: x + width / 2, centerY: y + 6, width: width / 2, font: .systemFont(ofSize: 9.5),
                 color: palette.tertiary, alignment: .right)
        }
    }

    func drawZoom(_ metric: SystemStatsView.Metric, palette: DocksidePalette) {
        guard let tile = tiles.first(where: { $0.metric == metric }) else { return }
        let back = backRect
        (hoverBack ? palette.track : palette.ghostWhite).setFill()
        NSBezierPath(roundedRect: back, xRadius: 12, yRadius: 12).fill()
        line("← All stats", x: back.minX, centerY: back.midY, width: back.width, font: .systemFont(ofSize: 11, weight: .semibold),
             color: palette.primary, alignment: .center)
        let nameFont = NSFont.systemFont(ofSize: 15, weight: .bold)
        let nameWidth = ceil(textSize(tile.title, font: nameFont).width)
        line(tile.title, x: back.maxX + 10, centerY: 22, width: nameWidth + 2, font: nameFont, color: palette.primary)
        line("last 60 s", x: back.maxX + 10 + nameWidth + 8, centerY: 23, width: 70, font: .systemFont(ofSize: 11),
             color: palette.tertiary)
        drawBigValue(tile.zoomLive, right: bounds.width - pad, centerY: 22, palette: palette)

        let chart = chartRect
        drawChart(tile, in: chart, palette: palette)
        let stripTop = chart.maxY + 8
        let cells = summaryCells(tile)
        let cellWidth = (chart.width - 18) / 4
        for (index, cell) in cells.enumerated() {
            let rect = NSRect(x: chart.minX + CGFloat(index) * (cellWidth + 6), y: stripTop, width: cellWidth, height: 44)
            palette.tile.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            NSAttributedString(string: cell.0.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold), .foregroundColor: palette.tertiary, .kern: 0.5])
                .draw(at: NSPoint(x: rect.minX + 7, y: rect.minY + 6))
            line(cell.1, x: rect.minX + 7, centerY: rect.minY + 31, width: rect.width - 10,
                 font: .monospacedDigitSystemFont(ofSize: 13, weight: .bold), color: palette.primary)
        }

        let railX = pad + Self.zoomLeft + Self.zoomColumnGap
        let rail = NSRect(x: railX, y: Self.zoomBodyTop, width: bounds.width - pad - railX, height: zoomBodyHeight)
        let card = NSBezierPath(roundedRect: rail.insetBy(dx: 0.25, dy: 0.25), xRadius: 10, yRadius: 10)
        palette.tile.setFill()
        card.fill()
        palette.border.setStroke()
        card.lineWidth = 0.5
        card.stroke()
        drawBreakdown(tile, in: rail.insetBy(dx: 10, dy: 9), palette: palette)

        let footY = bounds.height - 19
        let font = NSFont.systemFont(ofSize: 10)
        let exit = "all stats"
        let exitWidth = ceil(textSize(exit, font: font).width)
        let keyWidth = ceil(textSize("esc", font: font).width) + 10
        line(exit, x: bounds.width - pad - exitWidth, centerY: footY, width: exitWidth + 2, font: font, color: palette.tertiary)
        let box = NSRect(x: bounds.width - pad - exitWidth - 4 - keyWidth, y: footY - 7, width: keyWidth, height: 14)
        let boxPath = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        palette.border.setStroke()
        boxPath.lineWidth = 0.75
        boxPath.stroke()
        line("esc", x: box.minX, centerY: box.midY, width: keyWidth, font: font, color: palette.tertiary, alignment: .center)
        line(Self.samplingNote, x: pad, centerY: footY, width: 200, font: font, color: palette.tertiary)

        if let scrub, let tip = scrubTip(tile, in: chart, at: scrub, palette: palette) {
            stroke(NSPoint(x: tip.x, y: chart.minY + 6), NSPoint(x: tip.x, y: chart.maxY - 20),
                   color: palette.primary.withAlphaComponent(0.4), width: 0.8)
            let dot = NSBezierPath(ovalIn: NSRect(x: tip.x - 3, y: tip.y - 3, width: 6, height: 6))
            tip.color.setFill()
            dot.fill()
            palette.plate.setStroke()
            dot.lineWidth = 1
            dot.stroke()
            drawChartTooltip(tip.lines, at: tip.x, in: chart, palette: palette)
        }
    }

    private func drawBigValue(_ text: String, right: CGFloat, centerY: CGFloat, palette: DocksidePalette) {
        let split = text.firstIndex { !($0.isNumber || $0 == "." || $0 == "-" || $0 == ",") } ?? text.endIndex
        let digits = String(text[..<split]), unit = String(text[split...])
        let font = NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .bold)
        let unitFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let unitWidth = ceil(textSize(unit, font: unitFont).width)
        let digitsWidth = ceil(textSize(digits, font: font).width)
        line(unit, x: right - unitWidth, centerY: centerY + 3, width: unitWidth + 2, font: unitFont, color: palette.secondary)
        line(digits, x: right - unitWidth - 1 - digitsWidth, centerY: centerY, width: digitsWidth + 2, font: font,
             color: palette.primary)
    }

    // MARK: Chart

    private struct Plot {
        let x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat

        init(_ rect: NSRect) {
            x0 = rect.minX + 42
            x1 = rect.maxX - 8
            y0 = rect.minY + 12
            y1 = rect.maxY - 20
        }

        func x(age: TimeInterval) -> CGFloat { x1 - (x1 - x0) * CGFloat(age / 60) }
    }

    private func level(_ tile: Tile, _ value: Double) -> CGFloat {
        let span = tile.range.upperBound - tile.range.lowerBound
        return CGFloat(min(1, max(0, (value - tile.range.lowerBound) / (span == 0 ? 1 : span))))
    }

    private func drawChart(_ tile: Tile, in rect: NSRect, palette: DocksidePalette) {
        let plot = Plot(rect)
        func y(_ level: CGFloat) -> CGFloat { plot.y1 - level * (plot.y1 - plot.y0) }
        for step in 0...4 {
            let major = step % 2 == 0
            stroke(NSPoint(x: plot.x0, y: y(CGFloat(step) / 4)), NSPoint(x: plot.x1, y: y(CGFloat(step) / 4)),
                   color: palette.border, width: major ? 0.8 : 0.6, dash: major ? [] : [1, 3])
        }
        let axis = NSFont.systemFont(ofSize: 9, weight: .medium)
        for step in [0, 2, 4] {
            let value = tile.range.lowerBound + (tile.range.upperBound - tile.range.lowerBound) * Double(step) / 4
            line(tile.axis(value), x: plot.x0 - 46, centerY: y(CGFloat(step) / 4), width: 40, font: axis, color: palette.tertiary,
                 alignment: .right)
        }
        for (age, label) in [(60.0, "−60 s"), (45, "−45 s"), (30, "−30 s"), (15, "−15 s"), (0, "now")] {
            let x = plot.x(age: age)
            stroke(NSPoint(x: x, y: plot.y1), NSPoint(x: x, y: plot.y1 + 3), color: palette.border, width: 0.8)
            switch age {
            case 60: line(label, x: x, centerY: plot.y1 + 13, width: 50, font: axis, color: palette.tertiary)
            case 0: line(label, x: x - 50, centerY: plot.y1 + 13, width: 50, font: axis, color: palette.tertiary, alignment: .right)
            default: line(label, x: x - 25, centerY: plot.y1 + 13, width: 50, font: axis, color: palette.tertiary, alignment: .center)
            }
        }
        let area = NSRect(x: plot.x0, y: plot.y0, width: plot.x1 - plot.x0, height: plot.y1 - plot.y0)
        if tile.metric == .temperature {
            drawThermalCurve(tile, in: area, palette: palette)
        } else {
            drawMinuteChart(tile.samples, now: now, range: tile.range, in: area, color: tile.color(palette), palette: palette,
                            flipped: true, levels: [])
        }
        let valid = tile.samples.filter { sample in
            sample.value != nil && (0...60).contains(now.timeIntervalSince(sample.at))
        }
        guard let peak = valid.max(by: { ($0.value ?? 0) < ($1.value ?? 0) }), let peakValue = peak.value else { return }
        let peakY = y(level(tile, peakValue))
        stroke(NSPoint(x: plot.x0, y: peakY), NSPoint(x: plot.x1, y: peakY), color: palette.primary.withAlphaComponent(0.6),
               width: 1, dash: [2, 3])
        let peakText = "peak " + tile.format(peakValue)
        let labelWidth = ceil(textSize(peakText, font: .systemFont(ofSize: 9, weight: .bold)).width)
        let labelX = min(max(plot.x(age: now.timeIntervalSince(peak.at)) - labelWidth / 2, plot.x0), plot.x1 - labelWidth)
        line(peakText, x: labelX, centerY: peakY - 7, width: labelWidth + 2, font: .systemFont(ofSize: 9, weight: .bold),
             color: palette.primary)
        if let last = valid.last, let value = last.value {
            let dot = NSBezierPath(ovalIn: NSRect(x: plot.x(age: now.timeIntervalSince(last.at)) - 3.6, y: y(level(tile, value)) - 3.6,
                                                  width: 7.2, height: 7.2))
            tile.color(palette).setFill()
            dot.fill()
            palette.primary.setStroke()
            dot.lineWidth = 1
            dot.stroke()
        }
    }

    /// The temperature line colored by the thermal band each stretch of it sits in.
    private func drawThermalCurve(_ tile: Tile, in area: NSRect, palette: DocksidePalette) {
        var previous: (point: NSPoint, value: Double)?
        for sample in tile.samples {
            guard let value = sample.value, value.isFinite, (0...60).contains(now.timeIntervalSince(sample.at)) else {
                previous = nil
                continue
            }
            let point = NSPoint(x: area.maxX - area.width * CGFloat(now.timeIntervalSince(sample.at) / 60),
                                y: area.maxY - level(tile, value) * area.height)
            if let previous {
                let fill = NSBezierPath()
                fill.move(to: previous.point)
                fill.line(to: point)
                fill.line(to: NSPoint(x: point.x, y: area.maxY))
                fill.line(to: NSPoint(x: previous.point.x, y: area.maxY))
                fill.close()
                palette.thermal((value + previous.value) / 2).withAlphaComponent(0.2).setFill()
                fill.fill()
                let segment = NSBezierPath()
                segment.move(to: previous.point)
                segment.line(to: point)
                segment.lineWidth = 2.2
                segment.lineCapStyle = .round
                palette.thermal((value + previous.value) / 2).setStroke()
                segment.stroke()
            }
            previous = (point, value)
        }
    }

    /// The tooltip for a pointer over the chart: the time under it and the reading recorded there.
    func scrubLines(at point: NSPoint) -> [String] {
        guard let zoom, let tile = tiles.first(where: { $0.metric == zoom }) else { return [] }
        return scrubTip(tile, in: chartRect, at: point, palette: docksidePalette)?.lines.map(\.text) ?? []
    }

    private func scrubTip(_ tile: Tile, in rect: NSRect, at point: NSPoint, palette: DocksidePalette)
        -> (lines: [TooltipLine], x: CGFloat, y: CGFloat, color: NSColor)? {
        let plot = Plot(rect)
        guard point.x >= plot.x0 - 1, point.x <= plot.x1 + 1, rect.contains(point) else { return nil }
        let age = 60 * Double(1 - min(1, max(0, (point.x - plot.x0) / (plot.x1 - plot.x0))))
        guard let nearest = tile.samples.min(by: {
            abs(now.timeIntervalSince($0.at) - age) < abs(now.timeIntervalSince($1.at) - age)
        }), abs(now.timeIntervalSince(nearest.at) - age) <= 1.5 else { return nil }
        let seconds = Int(age.rounded())
        var lines = [TooltipLine(color: nil, label: seconds == 0 ? "now" : "−\(seconds) s", value: nil)]
        guard let value = nearest.value, value.isFinite else {
            lines.append(TooltipLine(color: nil, label: "No reading", value: nil))
            return (lines, point.x, rect.midY, tile.color(palette))
        }
        let color = tile.metric == .temperature ? palette.thermal(value) : tile.color(palette)
        lines.append(TooltipLine(color: color, label: tile.title, value: tile.format(value)))
        return (lines, plot.x(age: now.timeIntervalSince(nearest.at)), plot.y1 - level(tile, value) * (plot.y1 - plot.y0), color)
    }

    // MARK: Breakdown rail

    private func appRows(_ rows: [AppRow], color: NSColor, in rect: NSRect, empty: String, palette: DocksidePalette) {
        guard !rows.isEmpty else {
            line(empty, x: rect.minX, centerY: rect.minY + 10, width: rect.width, font: .systemFont(ofSize: 10.5),
                 color: palette.tertiary)
            return
        }
        let top = rows.map(\.value).max() ?? 1
        for (index, row) in rows.prefix(5).enumerated() {
            let centerY = rect.minY + 10 + CGFloat(index) * 21
            if index > 0 {
                stroke(NSPoint(x: rect.minX, y: centerY - 10.5), NSPoint(x: rect.maxX, y: centerY - 10.5), color: palette.border,
                       width: 0.5)
            }
            let barWidth: CGFloat = rect.width > 190 ? 52 : 36, valueWidth: CGFloat = 46
            line(row.name, x: rect.minX, centerY: centerY, width: rect.width - barWidth - valueWidth - 12,
                 font: .systemFont(ofSize: 11), color: palette.primary)
            let bar = NSRect(x: rect.maxX - valueWidth - 6 - barWidth, y: centerY - 2.5, width: barWidth, height: 5)
            palette.ghost(color).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 2.5, yRadius: 2.5).fill()
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: bar.width * CGFloat(min(1, row.value / max(top, 0.0001))),
                                             height: 5), xRadius: 2.5, yRadius: 2.5).fill()
            line(row.text, x: rect.maxX - valueWidth, centerY: centerY, width: valueWidth,
                 font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold), color: palette.primary, alignment: .right)
        }
    }

    private func keyValue(_ label: String, _ value: String, y: CGFloat, in rect: NSRect, swatch: NSColor? = nil,
                          palette: DocksidePalette) {
        var left = rect.minX
        if let swatch {
            swatch.setFill()
            NSBezierPath(roundedRect: NSRect(x: left, y: y - 4, width: 8, height: 8), xRadius: 2.5, yRadius: 2.5).fill()
            left += 13
        }
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let valueWidth = min(rect.width * 0.62, ceil(textSize(value, font: valueFont).width) + 1)
        line(value, x: rect.maxX - valueWidth, centerY: y, width: valueWidth, font: valueFont, color: palette.primary, alignment: .right)
        line(label, x: left, centerY: y, width: max(0, rect.maxX - valueWidth - left - 6), font: .systemFont(ofSize: 11),
             color: palette.secondary)
    }

    /// The Live, Peak, Avg and Min cells under the zoomed chart. Live reads only the current reading, and shows a dash
    /// when it is unavailable; the other three come from the valid readings of the last 60 seconds.
    func summaryCells(_ tile: Tile) -> [(String, String)] {
        let values = tile.samples.compactMap(\.value).filter(\.isFinite)
        return [
            ("Live", tile.zoomLive.isEmpty ? "—" : tile.liveValue.map(tile.format) ?? "—"),
            ("Peak", values.max().map(tile.format) ?? "—"),
            ("Avg", values.isEmpty ? "—" : tile.format(values.reduce(0, +) / Double(values.count))),
            ("Min", values.min().map(tile.format) ?? "—")]
    }

    private func drawBreakdown(_ tile: Tile, in rect: NSRect, palette: DocksidePalette) {
        switch tile.metric {
        case .cpu:
            cap("Top CPU apps", trailing: "grouped by name", x: rect.minX, y: rect.minY, width: rect.width, palette: palette)
            appRows(detail.cpuApps, color: tile.color(palette), in: NSRect(x: rect.minX, y: rect.minY + 20, width: rect.width,
                                                                  height: rect.height - 20), empty: "Loading…", palette: palette)
        case .gpu:
            cap("Top GPU apps", trailing: "grouped by name", x: rect.minX, y: rect.minY, width: rect.width, palette: palette)
            appRows(detail.gpuApps, color: tile.color(palette), in: NSRect(x: rect.minX, y: rect.minY + 20, width: rect.width,
                                                                  height: rect.height - 20), empty: "No GPU app activity",
                    palette: palette)
        case .ram: drawMemoryBreakdown(tile, in: rect, palette: palette)
        case .temperature: drawThermalBreakdown(tile, in: rect, palette: palette)
        }
    }

    private func drawMemoryBreakdown(_ tile: Tile, in rect: NSRect, palette: DocksidePalette) {
        cap("Memory", trailing: detail.memory?.stage, x: rect.minX, y: rect.minY, width: rect.width, palette: palette)
        guard let memory = detail.memory, memory.physical > 0 else {
            line("Memory split unavailable", x: rect.minX, centerY: rect.minY + 30, width: rect.width,
                 font: .systemFont(ofSize: 10.5), color: palette.tertiary)
            return
        }
        let physical = Double(memory.physical)
        let barColor = palette.memory(.roomy)
        let bar = NSRect(x: rect.minX, y: rect.minY + 20, width: rect.width, height: 12)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bar, xRadius: 4, yRadius: 4).addClip()
        palette.ghost(barColor).setFill()
        bar.fill()
        let app = bar.width * CGFloat(Double(memory.appWired) / physical)
        let compressed = bar.width * CGFloat(Double(memory.compressed) / physical)
        barColor.setFill()
        NSRect(x: bar.minX, y: bar.minY, width: app, height: bar.height).fill()
        palette.ramCompressed.setFill()
        NSRect(x: bar.minX + app + 1.5, y: bar.minY, width: compressed, height: bar.height).fill()
        NSGraphicsContext.restoreGraphicsState()
        func gigabytes(_ bytes: UInt64) -> String { String(format: "%.1f GB", Double(bytes) / 1_073_741_824) }
        var y = bar.maxY + 12
        keyValue("App + Wired", gigabytes(memory.appWired), y: y, in: rect, swatch: barColor, palette: palette)
        y += 16
        keyValue("Compressed", gigabytes(memory.compressed), y: y, in: rect, swatch: palette.ramCompressed, palette: palette)
        y += 16
        keyValue("Free", gigabytes(memory.free), y: y, in: rect, swatch: palette.ghost(barColor), palette: palette)
        y += 16
        keyValue("Swap", (memory.swap.map(gigabytes) ?? "unavailable") + (memory.swapState.map { " · " + $0 } ?? ""), y: y,
                 in: rect, swatch: palette.parkedSwap, palette: palette)
        y += 14
        cap("Top RAM apps", x: rect.minX, y: y, width: rect.width, palette: palette)
        appRows(Array(detail.ramApps.prefix(3)), color: barColor, in: NSRect(x: rect.minX, y: y + 18, width: rect.width,
                                                                          height: rect.maxY - y - 18), empty: "Loading…",
                palette: palette)
    }

    private func drawThermalBreakdown(_ tile: Tile, in rect: NSRect, palette: DocksidePalette) {
        cap("Thermal band", trailing: "average CPU", x: rect.minX, y: rect.minY, width: rect.width, palette: palette)
        let low = tile.range.lowerBound, high = tile.range.upperBound
        let band = NSRect(x: rect.minX, y: rect.minY + 22, width: rect.width, height: 10)
        let stops = [35.0, 50, 68, 82, 95].map { palette.thermal($0) }
        let offsets = [35.0, 50, 68, 82, 95].map { CGFloat(($0 - low) / (high - low)) }
        if let gradient = NSGradient(colors: stops, atLocations: offsets, colorSpace: .sRGB) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: band, xRadius: 5, yRadius: 5).addClip()
            gradient.draw(in: band, angle: 0)
            NSGraphicsContext.restoreGraphicsState()
        }
        let labelFont = NSFont.systemFont(ofSize: 9)
        line(tile.axis(low), x: rect.minX, centerY: band.maxY + 9, width: 40, font: labelFont, color: palette.tertiary)
        line("cool", x: rect.minX + rect.width * 0.25, centerY: band.maxY + 9, width: 36, font: labelFont, color: palette.tertiary)
        line("warm", x: rect.minX + rect.width * 0.5, centerY: band.maxY + 9, width: 36, font: labelFont, color: palette.tertiary)
        line("hot", x: rect.minX + rect.width * 0.70, centerY: band.maxY + 9, width: 30, font: labelFont, color: palette.tertiary)
        line(tile.axis(high), x: rect.maxX - 40, centerY: band.maxY + 9, width: 40, font: labelFont, color: palette.tertiary,
             alignment: .right)
        guard let celsius = detail.thermalCelsius else {
            line("No temperature reading", x: rect.minX, centerY: band.maxY + 40, width: rect.width, font: .systemFont(ofSize: 10.5),
                 color: palette.tertiary)
            return
        }
        let markerX = band.minX + band.width * CGFloat(min(1, max(0, (celsius - low) / (high - low))))
        palette.primary.setFill()
        NSBezierPath(roundedRect: NSRect(x: markerX - 1.5, y: band.minY - 3, width: 3, height: band.height + 6), xRadius: 1.5,
                     yRadius: 1.5).fill()
        let state = celsius < 50 ? "Cool" : celsius < 68 ? "Normal" : celsius < 82 ? "Warm" : "Hot"
        var y = band.maxY + 34
        keyValue("State", state, y: y, in: rect, swatch: palette.thermal(celsius), palette: palette)
        y += 17
        keyValue("Reading", "CPU average", y: y, in: rect, palette: palette)
        let values = tile.samples.compactMap(\.value).filter(\.isFinite)
        y += 17
        keyValue("60 s peak", values.max().map(tile.format) ?? "—", y: y, in: rect, palette: palette)
        y += 17
        keyValue("60 s low", values.min().map(tile.format) ?? "—", y: y, in: rect, palette: palette)
    }
}
