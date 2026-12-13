import AppKit

@MainActor
enum SparkDrawing {
    static let detailFont = NSFont.systemFont(ofSize: 11)
    static let detailLineHeight: CGFloat = 16

    static func normal(_ status: SparkStatus, in cell: NSRect, scale s: CGFloat, now: Date,
                       palette: DocksidePalette, icon: NSImage?) {
        let x = cell.minX
        drawTinted(icon, in: NSRect(x: x, y: cell.maxY - 17 * s, width: 13 * s, height: 13 * s),
                 color: status.reachable ? palette.legible(palette.spark) : palette.secondary.withAlphaComponent(0.45))
        let name = status.models.first.map(displayName) ?? "Spark"
        let modelFont = NSFont.systemFont(ofSize: 9.5 * s, weight: .medium)
        let modelColor = status.reachable ? palette.primary : palette.secondary
        let modelX = x + 14 * s
        let modelY = cell.maxY - 17 * s
        let more = status.models.count > 1 ? "+\(status.models.count - 1)" : ""
        let moreWidth = more.isEmpty ? 0 : ceil(textSize(more, font: modelFont).width) + 4 * s
        let modelWidth = min(ceil(textSize(name, font: modelFont).width), cell.maxX - modelX - moreWidth)
        drawText(name, in: NSRect(x: modelX, y: modelY, width: modelWidth, height: 12 * s),
                 font: modelFont, color: modelColor)
        if moreWidth > 0 {
            drawText(more, in: NSRect(x: modelX + modelWidth + 4 * s, y: modelY,
                                     width: moreWidth - 4 * s, height: 12 * s),
                     font: modelFont, color: modelColor)
        }
        drawText(status.stateText(at: now), in: NSRect(x: x, y: 23.2 * s, width: cell.width, height: 11 * s),
                 font: .systemFont(ofSize: 8.5 * s, weight: .medium), color: palette.resetText)

        let pipWidth = drawLaneSquares(status, x: x, y: 14.5 * s, size: 8 * s,
                                       gap: 2.5 * s, shareGap: 3 * s, palette: palette)
        var speedX = x + pipWidth + 4 * s
        if status.reachable && status.waiting > 0 {
            let waiting = "+\(status.waiting)"
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5 * s, weight: .semibold)
            let width = ceil(textSize(waiting, font: font).width)
            drawText(waiting, in: NSRect(x: speedX, y: 12.5 * s, width: width, height: 13 * s), font: font,
                     color: palette.primary)
            speedX += width + 3 * s
        }
        drawSpeed(status, in: NSRect(x: speedX, y: 10.5 * s, width: cell.maxX - speedX, height: 18 * s),
                  numberSize: 14.5 * s, unitSize: 8.5 * s, palette: palette)
    }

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
                        shareGap: 2 * s, centered: true, palette: palette)
    }

    static func pinched(_ status: SparkStatus, center: NSPoint, height: CGFloat, palette: DocksidePalette) {
        let count = min(4, status.lanesTotal)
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
                        shareGap: 0, centered: true, palette: palette)
    }

    static func hoverDetails(_ status: SparkStatus) -> [String] {
        guard status.reachable else { return ["No answer from the Spark"] }
        guard status.waiting > 0 else { return status.models }
        let waiting = "\(status.waiting) waiting"
        guard let model = status.models.first else { return [waiting] }
        return [model + " · " + waiting] + status.models.dropFirst()
    }

    static func hover(_ status: SparkStatus, in row: NSRect, now: Date, palette: DocksidePalette) {
        guard row.width > 0 else { return }
        let titleY = row.maxY - 15
        let titleFont = NSFont.systemFont(ofSize: 12)
        let nameX = row.minX + 12
        let stateX = nameX + ceil(textSize("Spark", font: titleFont).width) + 4
        drawLane(NSRect(x: row.minX, y: titleY + 4, width: 6, height: 6), radius: 1.5,
                 status: status, lit: true, palette: palette)
        drawText("Spark", in: NSRect(x: nameX, y: titleY, width: stateX - nameX, height: 15),
                 font: titleFont, color: palette.secondary)
        drawText(status.stateText(at: now),
                 in: NSRect(x: stateX, y: titleY, width: row.maxX - stateX - 72, height: 15),
                 font: titleFont, color: palette.tertiary)
        drawSpeed(status, in: NSRect(x: row.midX, y: titleY, width: row.width / 2, height: 16),
                  numberSize: 13, unitSize: 12, palette: palette)

        let count = min(4, status.lanesTotal)
        let gap = min(3, row.width / CGFloat(count) * 0.2)
        let width = (row.width - CGFloat(count - 1) * gap) / CGFloat(count)
        let barY = titleY - 8.5
        for lane in 0..<count {
            drawLane(NSRect(x: row.minX + CGFloat(lane) * (width + gap), y: barY, width: width, height: 4.5),
                     radius: 2.25, status: status, lit: lane < occupied(status, shown: count),
                     palette: palette, unlit: palette.track)
        }
        if status.reachable {
            let share = CGFloat(min(status.lanesOurs, status.lanesTotal)) / CGFloat(status.lanesTotal)
            let center = row.minX + (width + gap) * CGFloat(count) * share - gap / 2
            let tickX = min(row.maxX - 2, max(row.minX, center - 1))
            palette.primary.setFill()
            NSRect(x: tickX, y: barY - 3, width: 2, height: 10.5).fill()
        }

        for (index, detail) in hoverDetails(status).enumerated() {
            drawText(detail, in: NSRect(x: row.minX, y: row.minY + 3 - CGFloat(index) * detailLineHeight,
                                        width: row.width, height: 14), font: detailFont, color: palette.secondary)
        }
    }

    static func accessibilityText(_ status: SparkStatus, at now: Date) -> String {
        let speed = status.reachable ? status.speedText.map { "\($0) tokens per second" } : nil
        let waiting = status.reachable && status.waiting > 0 ? "\(status.waiting) waiting" : nil
        return (["Spark \(status.stateText(at: now))"] + status.models + [speed, waiting].compactMap { $0 })
            .joined(separator: ", ")
    }

    private static func displayName(_ model: String) -> String {
        var parts = model.split(separator: "-")
        if parts.count > 1, let build = parts.last, build.count == 4, build.allSatisfy(\.isNumber) {
            parts.removeLast()
        }
        return parts.joined(separator: " ")
    }

    static func drawTinted(_ icon: NSImage?, in rect: NSRect, color: NSColor) {
        guard let icon, let context = NSGraphicsContext.current?.cgContext else { return }
        NSGraphicsContext.saveGraphicsState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        icon.draw(in: rect)
        context.setBlendMode(.sourceIn)
        context.setFillColor(color.cgColor)
        context.fill(rect)
        context.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func speedColor(_ status: SparkStatus, palette: DocksidePalette) -> NSColor {
        status.reachable && status.running > 0 && status.tps != nil ? palette.primary : palette.secondary
    }

    private static func drawSpeed(_ status: SparkStatus, in rect: NSRect, numberSize: CGFloat, unitSize: CGFloat,
                                  palette: DocksidePalette) {
        let speed = status.reachable ? status.speedText : nil
        let number = speed ?? "--"
        let unitFont = NSFont.systemFont(ofSize: unitSize, weight: .medium)
        let unitWidth = speed == nil ? 0 : ceil(textSize("tok/s", font: unitFont).width) + 3
        let numberWidth = rect.width - unitWidth
        guard numberWidth >= 5 else { return }
        let numberFont = fittedMeterFont(number, width: numberWidth, size: numberSize, weight: .bold)
        drawText(number, in: NSRect(x: rect.minX, y: rect.minY, width: numberWidth, height: rect.height),
                 font: numberFont,
                 color: speedColor(status, palette: palette), alignment: .right)
        if unitWidth > 0 {
            let unitHeight = rect.height - (numberFont.ascender - unitFont.ascender)
            drawText("tok/s", in: NSRect(x: rect.maxX - unitWidth, y: rect.minY, width: unitWidth, height: unitHeight),
                     font: unitFont, color: palette.resetText, alignment: .right)
        }
    }

    @discardableResult
    private static func drawLaneSquares(_ status: SparkStatus, x: CGFloat, y: CGFloat, size: CGFloat, gap: CGFloat,
                                        shareGap: CGFloat, centered: Bool = false, palette: DocksidePalette) -> CGFloat {
        let count = min(4, status.lanesTotal)
        let ownShare = min(status.lanesTotal, status.lanesOurs)
        let ourBoundary = Int((CGFloat(ownShare) / CGFloat(status.lanesTotal) * CGFloat(count)).rounded())
        let extra = (1..<count).contains(ourBoundary) ? shareGap : 0
        let width = CGFloat(count) * (size + gap) - gap + extra
        let start = centered ? x - width / 2 : x
        for lane in 0..<count {
            let left = start + CGFloat(lane) * (size + gap) + (lane >= ourBoundary ? extra : 0)
            drawLane(NSRect(x: left, y: y, width: size, height: size), radius: size * 0.27,
                     status: status, lit: lane < occupied(status, shown: count), palette: palette)
        }
        return width
    }

    private static func occupied(_ status: SparkStatus, shown count: Int) -> Int {
        let busy = CGFloat(min(status.running, status.lanesTotal)) / CGFloat(status.lanesTotal)
        return Int((busy * CGFloat(count)).rounded(.up))
    }

    private static func drawLane(_ rect: NSRect, radius: CGFloat, status: SparkStatus, lit: Bool,
                                 palette: DocksidePalette, unlit: NSColor? = nil) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if status.reachable {
            let color = palette.spark
            (lit ? color : unlit ?? palette.ghost(color)).setFill()
            path.fill()
        } else {
            palette.secondary.withAlphaComponent(0.4).setStroke()
            path.lineWidth = 0.65
            path.setLineDash([1.4, 1.4], count: 2, phase: 0)
            path.stroke()
        }
    }
}
