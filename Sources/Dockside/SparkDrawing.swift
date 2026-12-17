import AppKit

@MainActor
enum SparkDrawing {
    /// The compact stack (lanes, label, speed, bolt) is 48.5 points tall at scale 1; it shrinks with the
    /// cell so the bolt and the speed readout never overlap on a short Dock.
    private static let compactStackHeight: CGFloat = 48.5

    static func compact(_ status: SparkStatus, in cell: NSRect, scale: CGFloat,
                        palette: DocksidePalette, icon: NSImage?) {
        let s = min(scale, cell.height / compactStackHeight)
        let floor = cell.minY
        drawTinted(icon, in: NSRect(x: cell.midX - 6.5 * s, y: cell.maxY - 17 * s, width: 13 * s, height: 13 * s),
                 color: status.reachable ? palette.legible(palette.spark) : palette.secondary.withAlphaComponent(0.45))
        drawText(status.reachable ? status.speedText ?? "--" : "--",
                 in: NSRect(x: cell.minX, y: floor + 17.5 * s, width: cell.width, height: 14 * s),
                 font: .monospacedDigitSystemFont(ofSize: 10.1 * s, weight: .semibold),
                 color: speedColor(status, palette: palette), alignment: .center)
        drawText(status.reachable ? "tok/s" : "offline",
                 in: NSRect(x: cell.minX, y: floor + 9.5 * s, width: cell.width, height: 10 * s),
                 font: .systemFont(ofSize: 7.5 * s, weight: .medium), color: palette.resetText, alignment: .center)
        drawLaneSquares(status, x: cell.midX, y: floor + 4.5 * s, size: 5 * s, gap: 2 * s,
                        shareGap: 2 * s, palette: palette)
    }

    /// The Spark cell at the approved geometry (points at a 50-point Dock): bolt top left, the speed top right,
    /// the lane row on the same baseline as every account's weekly bar, and the state text with "tok/s" below.
    static func normal(_ status: SparkStatus, in cell: NSRect, scale s: CGFloat, theme: DocksideTheme,
                       palette: DocksidePalette, icon: NSImage?, at now: Date) {
        let top = cell.maxY
        drawTinted(icon, in: NSRect(x: cell.minX, y: top - 18 * s, width: 13 * s, height: 13 * s),
                   color: status.reachable ? palette.legible(palette.spark) : palette.secondary.withAlphaComponent(0.45))
        drawRightNumber(status.reachable ? status.speedText ?? "--" : "--", unit: nil, right: cell.maxX, top: top - 4 * s,
                        width: cell.width - 17 * s, scale: s, color: speedColor(status, palette: palette),
                        unitColor: palette.secondary, digitSize: 14.5, unitSize: 9.5)
        drawLaneRow(status, in: NSRect(x: cell.minX, y: top - 31 * s, width: cell.width, height: 8 * s),
                    gap: 2.5 * s, shareGap: 3 * s, rounded: theme == .glass || theme == .ticks, palette: palette)
        let font = NSFont.systemFont(ofSize: 8.5 * s, weight: .medium)
        let row = NSRect(x: cell.minX, y: top - 47.5 * s, width: cell.width, height: 11.5 * s)
        var stateWidth = row.width
        if status.reachable {
            let unit = "tok/s"
            let unitWidth = ceil(textSize(unit, font: font).width)
            drawText(unit, in: NSRect(x: row.maxX - unitWidth - 1, y: row.minY, width: unitWidth + 1, height: row.height),
                     font: font, color: palette.secondary, alignment: .right)
            stateWidth = row.width - unitWidth - 4 * s
        }
        drawText(status.stateText(at: now), in: NSRect(x: row.minX, y: row.minY, width: max(0, stateWidth), height: row.height),
                 font: font, color: palette.secondary)
    }

    /// One block per lane: running lanes lit, idle lanes ghosted, and the lanes beyond the ones we own set
    /// apart by a wider gap. An unreachable Spark draws dashed outlines.
    static func drawLaneRow(_ status: SparkStatus, in bar: NSRect, gap: CGFloat, shareGap: CGFloat, rounded: Bool,
                            palette: DocksidePalette, running: Int? = nil) {
        let total = min(status.lanesTotal, 12)
        guard total > 0 else { return }
        let owned = min(status.lanesOurs, total)
        let share = (1..<total).contains(owned) ? shareGap : 0
        let width = (bar.width - gap * CGFloat(total - 1) - share) / CGFloat(total)
        let radius = rounded ? min(width, bar.height) * 0.3 : 0
        let lit = min(running ?? status.running, total)
        for lane in 0..<total {
            let rect = NSRect(x: bar.minX + CGFloat(lane) * (width + gap) + (lane >= owned ? share : 0),
                              y: bar.minY, width: width, height: bar.height)
            drawLane(rect, radius: radius, status: status, lit: lane < lit, palette: palette)
        }
    }

    static func pinched(_ status: SparkStatus, center: NSPoint, height: CGFloat, palette: DocksidePalette) {
        let count = min(4, status.lanesTotal)
        guard count > 0 else { return }
        let step = min(7, height / CGFloat(count))
        let tick = step * 0.7
        let start = center.y - (CGFloat(count - 1) * step + tick) / 2
        for lane in 0..<count {
            drawLane(NSRect(x: center.x - 1.75, y: start + CGFloat(lane) * step, width: 3.5, height: tick),
                     radius: 1, status: status, lit: lane < occupied(status, shown: count), palette: palette)
        }
    }

    static func micro(_ status: SparkStatus, center: NSPoint, palette: DocksidePalette) {
        drawLaneSquares(status, x: center.x, y: center.y - 1, size: 2, gap: 1.5,
                        shareGap: 0, palette: palette)
    }

    static func accessibilityText(_ status: SparkStatus, at now: Date, includesSpeed: Bool = true) -> String {
        let speed = status.reachable && includesSpeed ? status.speedText.map { "\($0) tokens per second" } : nil
        let waiting = status.reachable && status.waiting > 0 ? "\(status.waiting) waiting" : nil
        return (["Spark \(status.stateText(at: now))"] + status.models + [speed, waiting].compactMap { $0 })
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

    private static func speedColor(_ status: SparkStatus, palette: DocksidePalette) -> NSColor {
        status.reachable && status.running > 0 && status.tps != nil ? palette.primary : palette.secondary
    }

    private static func drawLaneSquares(_ status: SparkStatus, x: CGFloat, y: CGFloat, size: CGFloat, gap: CGFloat,
                                        shareGap: CGFloat, palette: DocksidePalette) {
        let count = min(4, status.lanesTotal)
        guard count > 0 else { return }
        let ownShare = min(status.lanesTotal, status.lanesOurs)
        let ourBoundary = Int((CGFloat(ownShare) / CGFloat(status.lanesTotal) * CGFloat(count)).rounded())
        let extra = (1..<count).contains(ourBoundary) ? shareGap : 0
        let width = CGFloat(count) * (size + gap) - gap + extra
        let start = x - width / 2
        for lane in 0..<count {
            let left = start + CGFloat(lane) * (size + gap) + (lane >= ourBoundary ? extra : 0)
            drawLane(NSRect(x: left, y: y, width: size, height: size), radius: size * 0.27,
                     status: status, lit: lane < occupied(status, shown: count), palette: palette)
        }
    }

    private static func occupied(_ status: SparkStatus, shown count: Int) -> Int {
        let busy = CGFloat(min(status.running, status.lanesTotal)) / CGFloat(status.lanesTotal)
        return Int((busy * CGFloat(count)).rounded(.up))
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
