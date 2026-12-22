import AppKit

/// The lanes drawn for a Spark status under the Spark Lanes setting, and the sessions that did not fit.
struct SparkLanes: Equatable {
    /// Lanes the Spark reports.
    let reported: Int
    /// Lanes drawn: the setting when it is 1...12, else the reported count (at most 12).
    let shown: Int
    /// Drawn lanes that are busy.
    let lit: Int
    /// Busy sessions past the last drawn lane.
    let hiddenBusy: Int
    /// Sessions waiting for a lane, plus the busy ones past the last drawn lane. Zero while offline.
    let extraWaiting: Int

    init(_ status: SparkStatus, setting: Int, running: Int? = nil) {
        reported = status.lanesTotal
        shown = setting > 0 ? min(12, max(1, setting)) : min(12, max(0, status.lanesTotal))
        let busy = status.reachable ? min(SparkStatus.maxCount, max(0, running ?? status.busyLanes)) : 0
        lit = min(busy, shown)
        hiddenBusy = max(0, busy - shown)
        let (queued, overflow) = max(0, status.waiting).addingReportingOverflow(hiddenBusy)
        extraWaiting = status.reachable ? (overflow ? Int.max : queued) : 0
    }
}

@MainActor
enum SparkDrawing {
    /// The compact stack (lanes, label, speed, bolt) is 48.5 points tall at scale 1; it shrinks with the
    /// cell so the bolt and the speed readout never overlap on a short Dock.
    private static let compactStackHeight: CGFloat = 48.5

    static func compact(_ status: SparkStatus, lanes setting: Int = 0, averageSpeed: Double? = nil, in cell: NSRect,
                        scale: CGFloat, palette: DocksidePalette, icon: NSImage?, at now: Date = Date()) {
        let s = min(scale, cell.height / compactStackHeight)
        let floor = cell.minY
        let lanes = SparkLanes(status, setting: setting)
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
        let headline = shownHeadline(status, averageSpeed: averageSpeed)
        drawText(headline.map { SparkStatus.speedString($0.value) } ?? "--",
                 in: NSRect(x: cell.minX, y: floor + 17.5 * s, width: cell.width, height: 14 * s),
                 font: .monospacedDigitSystemFont(ofSize: 10.1 * s, weight: .semibold),
                 color: speedColor(status, headline: headline, at: now, palette: palette), alignment: .center)
        let unitFont = NSFont.systemFont(ofSize: 7.5 * s, weight: .medium)
        var unit = status.reachable ? "tok/s" : "offline"
        var unitColor = palette.resetText
        // A throttled decode says so where the unit goes; the cell has no room for the whole phase word.
        if status.effectivePhase(at: now) == .mixed {
            unit = "throttled"
            unitColor = palette.legible(palette.amber)
        } else if let headline, let date = status.ageDate(of: headline, at: now) {
            // An old average carries its age beside the unit where the cell has room.
            let aged = "\(unit) · \(SparkStatus.shortAge(of: date, at: now))"
            if ceil(textSize(aged, font: unitFont).width) <= cell.width { unit = aged }
        }
        drawText(unit, in: NSRect(x: cell.minX, y: floor + 9.5 * s, width: cell.width, height: 10 * s),
                 font: unitFont, color: unitColor, alignment: .center)
        drawLaneSquares(status, lanes: lanes, x: cell.midX, y: floor + 4.5 * s, size: 5 * s, gap: 2 * s,
                        palette: palette)
    }

    /// The Spark cell at the approved geometry (points at a 50-point Dock): bolt top left, the active average
    /// speed top right, the lane row on the same baseline as every account's weekly bar, and the phase/state text
    /// with "tok/s" below.
    static func normal(_ status: SparkStatus, lanes setting: Int = 0, averageSpeed: Double? = nil, in cell: NSRect,
                       scale s: CGFloat, theme: DocksideTheme, palette: DocksidePalette, icon: NSImage?, at now: Date) {
        let top = cell.maxY
        let lanes = SparkLanes(status, setting: setting)
        drawTinted(icon, in: NSRect(x: cell.minX, y: top - 18 * s, width: 13 * s, height: 13 * s),
                   color: status.reachable ? palette.legible(palette.spark) : palette.secondary.withAlphaComponent(0.45))
        // The speed takes its width first; the waiting pill fills what is left beside the bolt.
        let headline = shownHeadline(status, averageSpeed: averageSpeed)
        let speedLeft = drawRightNumber(headline.map { SparkStatus.speedString($0.value) } ?? "--",
                                        unit: nil, right: cell.maxX,
                                        top: top - 4 * s, width: cell.width - 17 * s, scale: s,
                                        color: speedColor(status, headline: headline, at: now, palette: palette),
                                        unitColor: palette.secondary, digitSize: 14.5, unitSize: 9.5)
        if status.reachable, lanes.extraWaiting > 0 {
            drawWaitingPill(lanes.extraWaiting, x: cell.minX + 16 * s, centerY: top - 11.5 * s, height: 12 * s,
                            maxRight: speedLeft - 3 * s, fontSize: 9 * s, radius: 3.5 * s, palette: palette)
        }
        drawLaneRow(status, lanes: lanes, in: NSRect(x: cell.minX, y: top - 31 * s, width: cell.width, height: 8 * s),
                    gap: 2.5 * s, rounded: theme == .glass || theme == .ticks, palette: palette)
        let font = NSFont.systemFont(ofSize: 8.5 * s, weight: .medium)
        let row = NSRect(x: cell.minX, y: top - 47.5 * s, width: cell.width, height: 11.5 * s)
        let unit = "tok/s"
        let unitWidth = ceil(textSize(unit, font: font).width)
        var showsUnit = status.reachable || headline != nil
        var stateWidth = showsUnit ? row.width - unitWidth - 4 * s : row.width
        func fits(_ text: String, _ width: CGFloat) -> Bool { ceil(textSize(text, font: font).width) <= width }
        var state = status.bubbleStateText(at: now)
        if !fits(state, stateWidth) {
            if status.effectivePhase(at: now) == .mixed, fits(state, row.width) {
                // The phase word matters more than a unit under a number that is plainly a speed.
                showsUnit = false
                stateWidth = row.width
            } else {
                state = status.bubbleStateText(at: now, short: true)
            }
        }
        if showsUnit {
            drawText(unit, in: NSRect(x: row.maxX - unitWidth - 1, y: row.minY, width: unitWidth + 1, height: row.height),
                     font: font, color: palette.secondary, alignment: .right)
        }
        drawText(state, in: NSRect(x: row.minX, y: row.minY, width: max(0, stateWidth), height: row.height),
                 font: font, color: palette.secondary)
    }

    /// The number a Dock cell shows. Offline, only a Ladder's own last average stays, dimmed; a single old
    /// reading does not.
    private static func shownHeadline(_ status: SparkStatus, averageSpeed: Double?) -> SparkStatus.Headline? {
        let headline = status.headline(plottedAverage: averageSpeed)
        return status.reachable || headline?.isCarried == true ? headline : nil
    }

    /// One block per lane, all the same width with the same gap: running lanes lit, idle lanes ghosted.
    /// An unreachable Spark draws dashed outlines.
    static func drawLaneRow(_ status: SparkStatus, lanes: SparkLanes, in bar: NSRect, gap: CGFloat, rounded: Bool,
                            palette: DocksidePalette) {
        let total = lanes.shown
        guard total > 0 else { return }
        let width = (bar.width - gap * CGFloat(total - 1)) / CGFloat(total)
        let radius = rounded ? min(width, bar.height) * 0.3 : 0
        for lane in 0..<total {
            let rect = NSRect(x: bar.minX + CGFloat(lane) * (width + gap), y: bar.minY, width: width,
                              height: bar.height)
            drawLane(rect, radius: radius, status: status, lit: lane < lanes.lit, palette: palette)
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

    static func pinched(_ status: SparkStatus, lanes setting: Int = 0, center: NSPoint, height: CGFloat,
                        palette: DocksidePalette) {
        let lanes = SparkLanes(status, setting: setting)
        let count = min(4, lanes.shown)
        guard count > 0 else { return }
        let step = min(7, height / CGFloat(count))
        let tick = step * 0.7
        let start = center.y - (CGFloat(count - 1) * step + tick) / 2
        for lane in 0..<count {
            drawLane(NSRect(x: center.x - 1.75, y: start + CGFloat(lane) * step, width: 3.5, height: tick),
                     radius: 1, status: status, lit: lane < occupied(lanes, shown: count), palette: palette)
        }
    }

    static func micro(_ status: SparkStatus, lanes setting: Int = 0, center: NSPoint, palette: DocksidePalette) {
        drawLaneSquares(status, lanes: SparkLanes(status, setting: setting), x: center.x, y: center.y - 1, size: 2,
                        gap: 1.5, palette: palette)
    }

    static func accessibilityText(_ status: SparkStatus, lanes setting: Int = 0, averageSpeed: Double? = nil, at now: Date,
                                  includesSpeed: Bool = true) -> String {
        let speed = includesSpeed
            ? shownHeadline(status, averageSpeed: averageSpeed).map { headline -> String in
                let age = status.ageDate(of: headline, at: now).map { " from \(SparkStatus.longAge(of: $0, at: now))" }
                return "\(SparkStatus.speedString(headline.value)) tokens per second \(headline.label.lowercased())\(age ?? "")"
            }
            : nil
        let phase = status.hasActiveDecodeFields ? status.effectivePhase(at: now)?.label : nil
        let extra = SparkLanes(status, setting: setting).extraWaiting
        let waiting = status.reachable && extra > 0 ? "\(extra) waiting" : nil
        return (["Spark \(status.stateText(at: now))", phase] + status.models + [speed, status.prefillLine(at: now), waiting])
            .compactMap { $0 }
            .joined(separator: ", ")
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

    private static func drawLaneSquares(_ status: SparkStatus, lanes: SparkLanes, x: CGFloat, y: CGFloat,
                                        size: CGFloat, gap: CGFloat, palette: DocksidePalette) {
        let count = min(4, lanes.shown)
        guard count > 0 else { return }
        let width = CGFloat(count) * (size + gap) - gap
        let start = x - width / 2
        for lane in 0..<count {
            let left = start + CGFloat(lane) * (size + gap)
            drawLane(NSRect(x: left, y: y, width: size, height: size), radius: size * 0.27,
                     status: status, lit: lane < occupied(lanes, shown: count), palette: palette)
        }
    }

    /// Lit squares out of the few drawn, in proportion to the busy share of the lanes shown.
    private static func occupied(_ lanes: SparkLanes, shown count: Int) -> Int {
        guard lanes.shown > 0 else { return 0 }
        return Int((CGFloat(lanes.lit) / CGFloat(lanes.shown) * CGFloat(count)).rounded(.up))
    }

    private static func drawLane(_ rect: NSRect, radius: CGFloat, status: SparkStatus, lit: Bool,
                                palette: DocksidePalette) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if status.reachable {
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
