import AppKit

/// The lanes drawn for a Spark status under the Spark Lanes setting, and the sessions that did not fit.
struct SparkLanes: Equatable {
    /// Lanes the Spark reports.
    let reported: Int
    /// Lanes drawn: the setting when it is 1...16, else the reported count (at most 16).
    let shown: Int
    /// Drawn lanes that are busy.
    let lit: Int
    /// Busy sessions past the last drawn lane.
    let hiddenBusy: Int
    /// Sessions waiting for a lane, plus the busy ones past the last drawn lane. Zero while offline.
    let extraWaiting: Int
    /// False when offline, stale or undated: nothing is lit or queued, and the counts read as dashes.
    let known: Bool

    init(_ status: SparkStatus, setting: Int, running: Int? = nil, at now: Date = Date()) {
        reported = status.lanesTotal
        let most = DocksideSettings.sparkLaneRange.upperBound
        shown = setting > 0 ? min(most, max(1, setting)) : min(most, max(0, status.lanesTotal))
        known = status.countsKnown(at: now)
        let busy = known ? min(SparkStatus.maxCount, max(0, running ?? status.busyLanes(at: now))) : 0
        lit = min(busy, shown)
        hiddenBusy = max(0, busy - shown)
        let (queued, overflow) = max(0, status.waiting).addingReportingOverflow(hiddenBusy)
        extraWaiting = known ? (overflow ? Int.max : queued) : 0
    }

    var busyText: String { known ? "\(lit)/\(shown)" : "--" }
    var queuedText: String { known ? "\(extraWaiting)" : "--" }
}

@MainActor
enum SparkDrawing {
    /// The compact stack (lanes, label, speed, bolt) is 48.5 points tall at scale 1; it shrinks with the
    /// cell so the bolt and the speed readout never overlap on a short Dock.
    private static let compactStackHeight: CGFloat = 48.5

    static func compact(_ status: SparkStatus, lanes setting: Int = 0, averageSpeed: Double? = nil,
                        averageAt: Date? = nil, in cell: NSRect,
                        scale: CGFloat, palette: DocksidePalette, icon: NSImage?, at now: Date = Date()) {
        let s = min(scale, cell.height / compactStackHeight)
        let floor = cell.minY
        let lanes = SparkLanes(status, setting: setting, at: now)
        // Queued sessions add a "+N" badge; the bolt steps left to make room for it.
        let badge = status.reachable && lanes.extraWaiting > 0
        let bolt = NSRect(x: badge ? cell.minX + 3 * s : cell.midX - 6.5 * s, y: cell.maxY - 17 * s, width: 13 * s,
                          height: 13 * s)
        drawTinted(icon, in: bolt,
                   color: status.reachable ? palette.legible(palette.spark) : palette.secondary.withAlphaComponent(0.45))
        if badge {
            drawWaitingPill(lanes.extraWaiting, x: bolt.maxX + 2 * s, centerY: bolt.midY, height: 11 * s,
                            maxRight: cell.maxX, fontSize: 8 * s, radius: 3 * s, palette: palette)
        }
        let headline = status.headline(plottedAverage: averageSpeed, plottedAt: averageAt)
        let digits = headline.map { SparkStatus.speedString($0.value) } ?? "--"
        let speedInk = speedColor(status, headline: headline, at: now, palette: palette)
        let speedRect = NSRect(x: cell.minX, y: floor + 17.5 * s, width: cell.width, height: 14 * s)
        let speedFont = NSFont.monospacedDigitSystemFont(ofSize: 10.1 * s, weight: .semibold)
        let unitFont = NSFont.systemFont(ofSize: 7.5 * s, weight: .medium)
        let unitRect = NSRect(x: cell.minX, y: floor + 9.5 * s, width: cell.width, height: 10 * s)
        if status.effectivePhase(at: now) == .mixed {
            // The row under the number says throttled, so the unit moves up beside the number.
            func line(_ unit: String, shrink: CGFloat = 1) -> NSAttributedString {
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                func sized(_ font: NSFont) -> NSFont {
                    NSFont(descriptor: font.fontDescriptor, size: font.pointSize * shrink) ?? font
                }
                let text = NSMutableAttributedString(string: digits, attributes: [
                    .font: sized(speedFont), .foregroundColor: speedInk, .paragraphStyle: style])
                text.append(NSAttributedString(string: " " + unit, attributes: [
                    .font: sized(unitFont), .foregroundColor: palette.resetText, .paragraphStyle: style]))
                return text
            }
            var text = line("tok/s")
            if ceil(text.size().width) > cell.width { text = line("t/s") }
            var shrink: CGFloat = 1
            while shrink > 0.3, ceil(text.size().width) > cell.width {
                shrink -= 0.02
                text = line("t/s", shrink: shrink)
            }
            text.draw(in: speedRect)
            let (word, font) = fitted(["throttled"], width: cell.width, font: unitFont)
            drawText(word, in: unitRect, font: font, color: palette.legible(palette.amber), alignment: .center)
        } else {
            let (number, numberFont) = fitted([digits], width: cell.width, font: speedFont)
            drawText(number, in: speedRect, font: numberFont, color: speedInk, alignment: .center)
            let (unit, font) = fitted(compactUnits(status, headline: headline, at: now), width: cell.width, font: unitFont)
            drawText(unit, in: unitRect, font: font, color: palette.resetText, alignment: .center)
        }
        drawLaneSquares(status, lanes: lanes, x: cell.midX, y: floor + 4.5 * s, size: 5 * s, gap: 2 * s,
                        palette: palette)
    }

    /// The compact row under the number, longest first. An average's age is never dropped: the words around it shorten.
    private static func compactUnits(_ status: SparkStatus, headline: SparkStatus.Headline?, at now: Date) -> [String] {
        let age = headline.flatMap { status.ageDate(of: $0, at: now) }.map { SparkStatus.shortAge(of: $0, at: now) }
        guard status.reachable, !status.isStale(at: now) else {
            let word = status.downWord(at: now)
            guard let age = age ?? headline?.at.map({ SparkStatus.shortAge(of: $0, at: now) }) else { return [word] }
            let short = word == "offline" ? "off" : word
            return ["\(word) · \(age)", "\(short) · \(age)", "\(short) \(age)"]
        }
        let average = headline.map { $0.source != .lastReading } ?? false
        guard let age else { return average ? ["avg tok/s", "tok/s"] : ["tok/s"] }
        return (average ? ["avg tok/s · \(age)"] : []) + ["tok/s · \(age)", "tok/s \(age)"]
    }

    /// The first text that fits, else the last one in a font small enough for it.
    private static func fitted(_ texts: [String], width: CGFloat, font: NSFont) -> (String, NSFont) {
        if let text = texts.first(where: { ceil(textSize($0, font: font).width) <= width }) { return (text, font) }
        let text = texts.last ?? ""
        var smaller = font
        while smaller.pointSize > 4, ceil(textSize(text, font: smaller).width) > width {
            smaller = NSFont(descriptor: smaller.fontDescriptor, size: smaller.pointSize - 0.25) ?? smaller
        }
        return (text, smaller)
    }

    /// The Spark cell at the approved geometry (points at a 50-point Dock): bolt top left, the active average
    /// speed top right, the lane row on the same baseline as every account's weekly bar, and the phase/state text
    /// with "tok/s" below. While prefill runs, that text moves up to make a second row for the two live rates.
    static func normal(_ status: SparkStatus, lanes setting: Int = 0, averageSpeed: Double? = nil,
                       averageAt: Date? = nil, in cell: NSRect,
                       scale s: CGFloat, theme: DocksideTheme, palette: DocksidePalette, icon: NSImage?, at now: Date) {
        let top = cell.maxY
        let lanes = SparkLanes(status, setting: setting, at: now)
        drawTinted(icon, in: NSRect(x: cell.minX, y: top - 18 * s, width: 13 * s, height: 13 * s),
                   color: status.reachable ? palette.legible(palette.spark) : palette.secondary.withAlphaComponent(0.45))
        // The speed takes its width first, then its "avg" label; the waiting pill fills what is left beside the bolt.
        let headline = status.headline(plottedAverage: averageSpeed, plottedAt: averageAt)
        let speedLeft = drawRightNumber(headline.map { SparkStatus.speedString($0.value) } ?? "--",
                                        unit: nil, right: cell.maxX,
                                        top: top - 4 * s, width: cell.width - 17 * s, scale: s,
                                        color: speedColor(status, headline: headline, at: now, palette: palette),
                                        unitColor: palette.secondary, digitSize: 14.5, unitSize: 9.5)
        let pillLeft = cell.minX + 16 * s
        let waiting = status.reachable ? lanes.extraWaiting : 0
        var pillRight = speedLeft - 3 * s
        if let headline, headline.source != .lastReading {
            let font = NSFont.systemFont(ofSize: 7.5 * s, weight: .medium)
            let width = ceil(textSize("avg", font: font).width) + 1
            let left = speedLeft - 1.5 * s - width
            let roomForPill = waiting == 0
                || fitWaitingPill(waiting, maxWidth: left - s - pillLeft, height: 12 * s, fontSize: 9 * s) != nil
            if left >= pillLeft - 2 * s, roomForPill {
                drawText("avg", in: NSRect(x: left, y: top - 19.3 * s, width: width, height: 9.5 * s),
                         font: font, color: palette.secondary)
                pillRight = left - s
            }
        }
        if waiting > 0 {
            drawWaitingPill(waiting, x: pillLeft, centerY: top - 11.5 * s, height: 12 * s,
                            maxRight: pillRight, fontSize: 9 * s, radius: 3.5 * s, palette: palette)
        }
        // Many lanes give up gap before block width.
        let laneGap: CGFloat = (lanes.shown > 12 ? 1.2 : lanes.shown > 8 ? 1.8 : 2.5) * s
        drawLaneRow(status, lanes: lanes, in: NSRect(x: cell.minX, y: top - 31 * s, width: cell.width, height: 8 * s),
                    gap: laneGap, rounded: theme == .glass || theme == .ticks, palette: palette)
        let unit = "tok/s"
        let rates = status.prefillForms(at: now)
        let prefilling = !rates.isEmpty
        let font = NSFont.systemFont(ofSize: (prefilling ? 7.5 : 8.5) * s, weight: .medium)
        let row = prefilling ? NSRect(x: cell.minX, y: top - 40.5 * s, width: cell.width, height: 9.5 * s)
            : NSRect(x: cell.minX, y: top - 47.5 * s, width: cell.width, height: 11.5 * s)
        let unitWidth = ceil(textSize(unit, font: font).width)
        var showsUnit = status.reachable || headline != nil
        var stateWidth = showsUnit ? row.width - unitWidth - 4 * s : row.width
        func fits(_ text: String, _ width: CGFloat) -> Bool { ceil(textSize(text, font: font).width) <= width }
        var state = status.bubbleStateText(at: now, headline: headline)
        if !fits(state, stateWidth) {
            state = status.bubbleStateText(at: now, short: true, headline: headline)
            // The phase and its age matter more than a unit under a number that is plainly a speed.
            if !fits(state, stateWidth) {
                showsUnit = false
                stateWidth = row.width
                let full = status.bubbleStateText(at: now, headline: headline)
                if fits(full, stateWidth) { state = full }
            }
        }
        if showsUnit {
            drawText(unit, in: NSRect(x: row.maxX - unitWidth - 1, y: row.minY, width: unitWidth + 1, height: row.height),
                     font: font, color: palette.secondary, alignment: .right)
        }
        let throttled = status.effectivePhase(at: now) == .mixed
        let (shownState, stateFont) = fitted([state], width: stateWidth, font: font)
        drawText(shownState, in: NSRect(x: row.minX, y: row.minY, width: max(0, stateWidth), height: row.height),
                 font: stateFont, color: throttled ? palette.legible(palette.amber) : palette.secondary)
        if prefilling {
            let (text, rateFont) = fitted(rates, width: cell.width,
                                          font: .monospacedDigitSystemFont(ofSize: 7.5 * s, weight: .medium))
            drawText(text, in: NSRect(x: cell.minX, y: top - 49.5 * s, width: cell.width, height: 9.5 * s),
                     font: rateFont, color: palette.primary)
        }
    }

    /// One block per lane, all the same width with the same gap: running lanes lit, idle lanes ghosted.
    /// Lanes whose occupancy is unknown draw dashed outlines.
    static func drawLaneRow(_ status: SparkStatus, lanes: SparkLanes, in bar: NSRect, gap: CGFloat, rounded: Bool,
                            palette: DocksidePalette) {
        let total = lanes.shown
        guard total > 0 else { return }
        let width = (bar.width - gap * CGFloat(total - 1)) / CGFloat(total)
        let radius = rounded ? min(width, bar.height) * 0.3 : 0
        for lane in 0..<total {
            let rect = NSRect(x: bar.minX + CGFloat(lane) * (width + gap), y: bar.minY, width: width,
                              height: bar.height)
            drawLane(rect, radius: radius, known: lanes.known, lit: lane < lanes.lit, palette: palette)
        }
    }

    static func pillFont(_ size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .bold) }

    /// The ink on a solid Spark-green fill: near-black on the dark palette's green, white on the light one's.
    static func pillInk(_ palette: DocksidePalette) -> NSColor { DocksidePalette.rgb(palette.dark ? 0x0C1500 : 0xFFFFFF) }

    /// The width a "+N" pill needs at this font size.
    static func pillWidth(_ count: Int, fontSize: CGFloat, padding: CGFloat) -> CGFloat {
        ceil(textSize("+\(count)", font: pillFont(fontSize)).width) + 2 * padding
    }

    /// Fits a "+N" label inside `maxWidth`, falling back to "99+" for three-digit counts in a tight cell.
    static func fitWaitingPill(_ count: Int, maxWidth: CGFloat, height: CGFloat, fontSize: CGFloat)
        -> (label: String, font: NSFont, width: CGFloat)? {
        func fit(_ label: String) -> (String, NSFont, CGFloat)? {
            var size = fontSize
            var padding = max(3, height * 0.34)
            var width = ceil(textSize(label, font: pillFont(size)).width) + 2 * padding
            while width > maxWidth, size > fontSize * 0.7 {
                padding = max(2, padding - 0.5)
                size -= 0.5
                width = ceil(textSize(label, font: pillFont(size)).width) + 2 * padding
            }
            return width <= maxWidth + 0.5 ? (label, pillFont(size), width) : nil
        }
        let candidates = count > 99 ? ["+\(count)", "99+"] : ["+\(count)"]
        return candidates.lazy.compactMap(fit).first
    }

    /// A solid Spark-green "+N" pill. It narrows its padding and text to stay left of `maxRight`, and shortens
    /// three-digit counts to "99+" when the full number does not fit in a tight cell.
    @discardableResult
    static func drawWaitingPill(_ count: Int, x: CGFloat, centerY: CGFloat, height: CGFloat, maxRight: CGFloat,
                                fontSize: CGFloat, radius: CGFloat, palette: DocksidePalette) -> NSRect? {
        guard let chosen = fitWaitingPill(count, maxWidth: maxRight - x, height: height, fontSize: fontSize) else {
            return nil
        }
        let rect = NSRect(x: x, y: centerY - height / 2, width: chosen.width, height: height)
        palette.spark.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        let textHeight = ceil(chosen.font.ascender - chosen.font.descender)
        drawText(chosen.label, in: NSRect(x: rect.minX, y: rect.midY - textHeight / 2, width: rect.width, height: textHeight),
                 font: chosen.font, color: pillInk(palette), alignment: .center)
        return rect
    }

    // Pinched, compact, and micro cells intentionally compress lanes into at most 4 proportional indicators; 1-16 per-lane blocks live in normal, overview, and zoom views.
    static func pinched(_ status: SparkStatus, lanes setting: Int = 0, center: NSPoint, height: CGFloat,
                        palette: DocksidePalette, at now: Date = Date()) {
        let lanes = SparkLanes(status, setting: setting, at: now)
        let count = min(4, lanes.shown)
        guard count > 0 else { return }
        let step = min(7, height / CGFloat(count))
        let tick = step * 0.7
        let start = center.y - (CGFloat(count - 1) * step + tick) / 2
        for lane in 0..<count {
            drawLane(NSRect(x: center.x - 1.75, y: start + CGFloat(lane) * step, width: 3.5, height: tick),
                     radius: 1, known: lanes.known, lit: lane < occupied(lanes, shown: count), palette: palette)
        }
    }

    static func micro(_ status: SparkStatus, lanes setting: Int = 0, center: NSPoint, palette: DocksidePalette,
                      at now: Date = Date()) {
        drawLaneSquares(status, lanes: SparkLanes(status, setting: setting, at: now), x: center.x, y: center.y - 1,
                        size: 2, gap: 1.5, palette: palette)
    }

    static func accessibilityText(_ status: SparkStatus, lanes setting: Int = 0, averageSpeed: Double? = nil,
                                  averageAt: Date? = nil,
                                  historyMinutes: Int = DocksideSettings.sparkHistoryDefault, at now: Date,
                                  includesSpeed: Bool = true) -> String {
        let speeds = includesSpeed
            ? spokenSpeeds(status, averageSpeed: averageSpeed, averageAt: averageAt,
                           historyMinutes: historyMinutes, at: now) : []
        let phase = status.hasActiveDecodeFields ? status.effectivePhase(at: now)?.label : nil
        let extra = SparkLanes(status, setting: setting, at: now).extraWaiting
        let waiting = status.reachable && extra > 0 ? "\(extra) waiting" : nil
        let state = status.reachable && !status.countsKnown(at: now) ? "busy count unavailable" : status.stateText(at: now)
        return (["Spark \(state)", phase] + status.models + speeds + [waiting])
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    /// The speeds as VoiceOver says them: what Spark is doing right now, then the average with its source and the
    /// interval it covers. Only the first is ever called live.
    static func spokenSpeeds(_ status: SparkStatus, averageSpeed: Double?, averageAt: Date? = nil, historyMinutes: Int,
                             at now: Date) -> [String] {
        func rate(_ value: Double) -> String { "\(SparkStatus.speedString(value)) tokens per second" }
        func perLane(_ value: Double) -> String { "\(SparkStatus.speedString(value)) per lane" }
        var parts: [String] = []
        let live = status.liveDecodeSpeed(at: now)
        if let live {
            parts.append("\(rate(live)) live decode")
            if status.hasActiveDecodeFields, let lane = status.laneTps { parts.append(perLane(lane)) }
        }
        if let prefill = status.livePrefill(at: now) { parts.append("prefill \(rate(prefill)) live") }
        guard let headline = status.headline(plottedAverage: averageSpeed, plottedAt: averageAt),
              live == nil || headline.source != .lastReading else { return parts }
        var average = rate(headline.value) + (live == nil ? " last" : "")
        switch headline.source {
        case .lastReading:
            average += " reading"
        case .plottedAverage:
            average += ", \(headline.label.lowercased()) over the last \(DocksideSettings.historySpoken(historyMinutes))"
        case .cleanAverage, .activeAverage:
            average += ", \(headline.label.lowercased())"
            if let window = status.activeWindowSeconds { average += " over the last \(SparkStatus.windowSpoken(window))" }
        case .lastCleanAverage, .lastAverage:
            average += ", \(headline.label.lowercased())"
        }
        parts.append(average)
        if let lane = status.laneAverage { parts.append("average \(perLane(lane))") }
        if let date = status.ageDate(of: headline, at: now) {
            let kind = headline.source == .lastReading ? "read" : "last average"
            parts.append("\(kind) \(SparkStatus.longAge(of: date, at: now))")
        }
        return parts
    }

    static func drawTinted(_ icon: NSImage?, in rect: NSRect, color: NSColor) {
        guard let icon, let context = NSGraphicsContext.current?.cgContext else { return }
        NSGraphicsContext.saveGraphicsState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                  hints: [.interpolation: NSImageInterpolation.high])
        context.setBlendMode(.sourceIn)
        context.setFillColor(color.cgColor)
        context.fill(rect)
        context.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func speedColor(_ status: SparkStatus, headline: SparkStatus.Headline?, at now: Date,
                                   palette: DocksidePalette) -> NSColor {
        guard let headline, !headline.isCarried, status.isLiveDecoding(at: now) else { return palette.secondary }
        return palette.primary
    }

    // Compact and micro cells intentionally compress lanes into at most 4 proportional blocks; 1-16 per-lane blocks live in normal, overview, and zoom views.
    private static func drawLaneSquares(_ status: SparkStatus, lanes: SparkLanes, x: CGFloat, y: CGFloat,
                                        size: CGFloat, gap: CGFloat, palette: DocksidePalette) {
        let count = min(4, lanes.shown)
        guard count > 0 else { return }
        let width = CGFloat(count) * (size + gap) - gap
        let start = x - width / 2
        for lane in 0..<count {
            let left = start + CGFloat(lane) * (size + gap)
            drawLane(NSRect(x: left, y: y, width: size, height: size), radius: size * 0.27,
                     known: lanes.known, lit: lane < occupied(lanes, shown: count), palette: palette)
        }
    }

    /// Lit squares out of the few drawn, in proportion to the busy share of the lanes shown.
    private static func occupied(_ lanes: SparkLanes, shown count: Int) -> Int {
        guard lanes.shown > 0 else { return 0 }
        return Int((CGFloat(lanes.lit) / CGFloat(lanes.shown) * CGFloat(count)).rounded(.up))
    }

    static func drawLane(_ rect: NSRect, radius: CGFloat, known: Bool, lit: Bool, palette: DocksidePalette) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if known {
            let color = palette.spark
            (lit ? color : palette.ghost(color)).setFill()
            path.fill()
        } else {
            palette.secondary.withAlphaComponent(0.4).setStroke()
            path.lineWidth = 0.65
            path.setLineDash([1.4, 1.4], count: 2, phase: 0)
            path.stroke()
        }
    }
}
