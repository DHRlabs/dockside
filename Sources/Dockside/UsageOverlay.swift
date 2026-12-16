import AppKit

@MainActor
final class HoverCardPanel: NSPanel {
    let card = UsageOverlayView()
    private let scroll = OverlayScrollView()
    private let backdrop: GlassBackdropView
    var onHover: ((Bool) -> Void)? {
        get { scroll.onHover }
        set { scroll.onHover = newValue }
    }

    init() {
        backdrop = GlassBackdropView(contentView: scroll, cornerRadius: 14)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        scroll.drawsBackground = false
        scroll.documentView = card
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        contentView = backdrop
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    func update(_ readings: [UsageReading], spark: SparkStatus?, sparkSamples: [MinuteSamples<Double?>.Sample]) {
        card.update(readings, spark: spark, sparkSamples: sparkSamples)
    }

    func size(maxWidth: CGFloat, maxHeight: CGFloat) -> NSSize {
        let size = card.fit(maxWidth: maxWidth)
        if card.frame.size != size { card.setFrameSize(size) }
        scroll.hasVerticalScroller = size.height > maxHeight
        return NSSize(width: size.width, height: min(size.height, maxHeight))
    }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        backdrop.setTheme(theme)
        card.needsDisplay = true
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    func show() {
        guard frame.height > 0 else { return }
        scroll.contentView.scroll(to: .zero)
        orderFrontRegardless()
    }

    func hide() { orderOut(nil) }
}

@MainActor
private final class OverlayScrollView: NSScrollView {
    var onHover: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

@MainActor
final class UsageOverlayView: NSView {
    private typealias Group = BubblePanel.UsageGroup
    private static let padding: CGFloat = 12
    private static let gap: CGFloat = 8
    private static let week: TimeInterval = 7 * 86400
    private static let small = NSFont.systemFont(ofSize: 10)
    private static let medium = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let number = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold)

    private var groups: [Group] = []
    private var spark: SparkStatus?
    private var sparkSamples: [MinuteSamples<Double?>.Sample] = []
    var now: Date?
    override var isFlipped: Bool { true }

    func update(_ readings: [UsageReading], spark: SparkStatus?, sparkSamples: [MinuteSamples<Double?>.Sample]) {
        groups = BubblePanel.groups(readings)
        self.spark = spark
        self.sparkSamples = sparkSamples
        let now = self.now ?? Date()
        let accounts = groups.map { group in
            ([group.name] + group.readings.map { reading in
                [reading.hoverOnly ? "Fable" : reading.isFiveHour ? "5h" : "Weekly",
                 reading.percentageText(at: now), resetText(reading, at: now), paceText(reading, at: now)]
                    .compactMap { $0 }.joined(separator: " ")
            } + (group.lead?.availableResets(at: now).map(\.expiryLine) ?? [])).joined(separator: ", ")
        }
        let sparkText = spark.map { status in
            let speed = status.speedText.map { "\($0) tokens per second \(isLive(status, at: now) ? "live" : "last")" }
            let model = SparkDrawing.accessibilityText(status, at: now, includesSpeed: false)
            return ([model, "\(status.lanesTotal) lanes", speed, "last 60 seconds"].compactMap { $0 }).joined(separator: ", ")
        }
        setAccessibilityElement(true)
        setAccessibilityLabel("AI Usage")
        setAccessibilityValue((["Weekly reset timeline"] + accounts + [sparkText].compactMap { $0 }).joined(separator: ". "))
        needsDisplay = true
    }

    private func columns(for width: CGFloat) -> Int {
        max(1, min(groups.count + (spark == nil ? 0 : 1), 3, Int((width - 16) / 196)))
    }

    func fit(maxWidth: CGFloat) -> NSSize {
        let count = min(3, max(1, groups.count + (spark == nil ? 0 : 1)))
        let width = min(maxWidth, max(330, CGFloat(count) * 200 + 16))
        return NSSize(width: width, height: layout(width: width, at: now ?? Date()).height)
    }

    private func layout(width: CGFloat, at now: Date) -> (height: CGFloat, timeline: CGFloat, cards: [NSRect]) {
        let columns = columns(for: width)
        let pad = Self.padding
        let gap = Self.gap
        let cardWidth = (width - 2 * pad - CGFloat(columns - 1) * gap) / CGFloat(columns)
        let markers = resetMarkers(at: now, width: width)
        let timeline: CGFloat = 48 + CGFloat((markers.map(\.tier).max() ?? 0) * 9)
        var y = 35 + timeline + gap
        var cards: [NSRect] = []
        var heights = groups.map { group -> CGFloat in
            let resets = group.lead?.availableResets(at: now).count ?? 0
            var height: CGFloat = 118
            if group.fiveHour != nil { height += 18 }
            if group.fable != nil { height += 18 }
            return height + CGFloat(resets * 15)
        }
        if let spark { heights.append(164 + CGFloat(min(4, max(0, spark.models.count - 1)) * 14)) }
        for start in stride(from: 0, to: heights.count, by: columns) {
            let row = heights[start..<min(start + columns, heights.count)]
            let height = row.max() ?? 0
            for (column, _) in row.enumerated() {
                cards.append(NSRect(x: pad + CGFloat(column) * (cardWidth + gap), y: y,
                                    width: cardWidth, height: height))
            }
            y += height + gap
        }
        if heights.isEmpty { y += 26 }
        return (y + 4, timeline, cards)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let now = self.now ?? Date()
        let palette = docksidePalette
        let layout = layout(width: bounds.width, at: now)
        let pad = Self.padding
        drawText("AI Usage", in: NSRect(x: pad, y: 10, width: 90, height: 21),
                 font: .systemFont(ofSize: 16, weight: .bold), color: palette.primary)
        drawText("Even pace · Projection", in: NSRect(x: 104, y: 14, width: bounds.width - 104 - pad, height: 15),
                 font: Self.small, color: palette.secondary, alignment: .right)
        drawTimeline(in: NSRect(x: pad, y: 35, width: bounds.width - 2 * pad, height: layout.timeline),
                     now: now, palette: palette)
        for (group, rect) in zip(groups, layout.cards) where needsToDraw(rect) {
            drawAccount(group, in: rect, now: now, palette: palette)
        }
        if let spark, let rect = layout.cards.last {
            if dirtyRect.intersects(rect) { drawSpark(spark, in: rect, now: now, palette: palette) }
        } else if groups.isEmpty {
            drawText("Waiting for usage readings", in: NSRect(x: pad, y: 90, width: bounds.width - 2 * pad, height: 18),
                     font: Self.medium, color: palette.secondary)
        }
    }

    private func drawAccount(_ group: Group, in rect: NSRect, now: Date, palette: DocksidePalette) {
        drawOverlayTile(rect, palette: palette)
        let x = rect.minX + 9
        let width = rect.width - 18
        let top = rect.minY + 8
        drawMark(group, in: NSRect(x: x, y: top + 3, width: 13, height: 13), palette: palette)
        drawText(group.name, in: NSRect(x: x + 19, y: top + 1, width: width - 70, height: 17),
                 font: Self.medium, color: palette.primary)
        let weekly = group.weekly
        drawText(weekly?.percentageText(at: now) ?? "--",
                 in: NSRect(x: x + width - 49, y: top - 2, width: 49, height: 22),
                 font: Self.number, color: palette.primary, alignment: .right)
        let resetCount = group.lead?.availableResets(at: now).count ?? 0
        let note = ["Weekly", weekly.flatMap { paceText($0, at: now) },
                    resetCount > 0 ? "↻\(resetCount) banked" : nil].compactMap { $0 }.joined(separator: " · ")
        drawText(note, in: NSRect(x: x, y: top + 22, width: width, height: 14),
                 font: Self.small, color: palette.secondary)
        let chart = NSRect(x: x + 2, y: top + 41, width: width - 4, height: 45)
        drawProjection(weekly, in: chart, at: now, color: palette.provider(group.barProvider), palette: palette)
        let reset = weekly.flatMap { resetText($0, at: now) } ?? "Weekly reset unavailable"
        drawText(reset, in: NSRect(x: x, y: top + 91, width: width, height: 14),
                 font: Self.small, color: palette.secondary)

        var y = top + 109
        for (label, reading, color) in [("5h", group.fiveHour, palette.fiveHour(group.barProvider)),
                                         ("Fable", group.fable, palette.fable)] {
            guard let reading else { continue }
            let percent = reading.percentageText(at: now)
            drawText(label, in: NSRect(x: x, y: y, width: 31, height: 14), font: Self.small, color: palette.secondary)
            let bar = NSRect(x: x + 34, y: y + 5, width: max(8, width - 111), height: 5)
            CockpitDraw.fillBar(bar, fraction: reading.share(at: now) ?? 0, radius: 2.5,
                                lit: color, ghost: palette.ghost(color))
            drawText(percent, in: NSRect(x: bar.maxX + 4, y: y, width: 33, height: 14),
                     font: .monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
                     color: palette.primary, alignment: .right)
            drawText(reading.compactReset(at: now) ?? "", in: NSRect(x: x + width - 34, y: y, width: 34, height: 14),
                     font: Self.small, color: palette.secondary, alignment: .right)
            y += 18
        }
        for reset in group.lead?.availableResets(at: now) ?? [] {
            drawText(reset.expiryLine, in: NSRect(x: x, y: y, width: width, height: 14),
                     font: Self.small, color: palette.secondary)
            y += 15
        }
    }

    private func drawProjection(_ reading: UsageReading?, in rect: NSRect, at now: Date,
                                color: NSColor, palette: DocksidePalette) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.maxY - y * rect.height)
        }
        ctx.saveGState()
        ctx.setLineWidth(0.65)
        ctx.setStrokeColor(palette.border.cgColor)
        for level in [0.0, 0.5, 1.0] {
            ctx.move(to: point(0, level))
            ctx.addLine(to: point(1, level))
        }
        ctx.strokePath()
        ctx.setStrokeColor(palette.secondary.withAlphaComponent(0.65).cgColor)
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        ctx.move(to: point(0, 0))
        ctx.addLine(to: point(1, 1))
        ctx.strokePath()
        if let reading, let elapsed = reading.pace(at: now), let used = reading.share(at: now) {
            let current = point(elapsed, used)
            ctx.setFillColor(color.withAlphaComponent(0.18).cgColor)
            ctx.move(to: point(0, 0))
            ctx.addLine(to: current)
            ctx.addLine(to: point(elapsed, 0))
            ctx.closePath()
            ctx.fillPath()

            ctx.setStrokeColor(color.cgColor)
            ctx.setLineDash(phase: 0, lengths: [])
            ctx.setLineWidth(1.5)
            ctx.move(to: point(0, 0))
            ctx.addLine(to: current)
            ctx.strokePath()
            if elapsed > 0, elapsed < 1 {
                let resetProjection = used / elapsed
                let endX = resetProjection > 1 ? 1 / resetProjection : 1
                let endpoint = point(endX, min(1, resetProjection))
                ctx.setLineDash(phase: 0, lengths: [0.5, 3])
                ctx.setLineCap(.round)
                ctx.move(to: current)
                ctx.addLine(to: endpoint)
                ctx.strokePath()
            }
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: current.x - 2.8, y: current.y - 2.8, width: 5.6, height: 5.6))
        }
        ctx.restoreGState()
    }

    private func resetMarkers(at now: Date, width: CGFloat) -> [(x: CGFloat, tier: Int, group: Group)] {
        let candidates = groups.compactMap { group -> (CGFloat, Group)? in
            guard let reading = group.weekly, reading.isWeekly, reading.isCurrent(at: now),
                  let reset = reading.resetsAt else { return nil }
            let fraction = reset.timeIntervalSince(now) / Self.week
            guard (0...1).contains(fraction) else { return nil }
            return (22 + (width - 44) * fraction, group)
        }.sorted { $0.0 < $1.0 }
        var lastX: [CGFloat] = []
        return candidates.map { x, group in
            let tier = lastX.firstIndex { x - $0 >= 11 } ?? lastX.count
            if tier == lastX.count { lastX.append(x) } else { lastX[tier] = x }
            return (x, tier, group)
        }
    }

    private func drawTimeline(in rect: NSRect, now: Date, palette: DocksidePalette) {
        drawOverlayTile(rect, palette: palette)
        drawText("Weekly resets", in: NSRect(x: rect.minX + 9, y: rect.minY + 4, width: rect.width - 18, height: 15),
                 font: Self.medium, color: palette.primary)
        let baseY = rect.maxY - 17
        let origin = rect.minX + 10
        let width = rect.width - 20
        CockpitDraw.roundTick(from: NSPoint(x: origin, y: baseY), to: NSPoint(x: origin + width, y: baseY),
                              width: 1, color: palette.border)
        for day in 0...7 {
            let x = origin + CGFloat(day) / 7 * width
            CockpitDraw.roundTick(from: NSPoint(x: x, y: baseY - 2), to: NSPoint(x: x, y: baseY + 2),
                                  width: 0.8, color: palette.secondary)
            let date = now.addingTimeInterval(Double(day) * 86400)
            let label = day == 0 ? "Now" : day == 7 ? "+7d" : date.formatted(.dateTime.weekday(.abbreviated))
            let labelWidth = min(38, width / 7)
            let left = day == 0 ? x - 4 : day == 7 ? x + 4 - labelWidth : x - labelWidth / 2
            drawText(label, in: NSRect(x: left, y: baseY + 3, width: labelWidth, height: 13),
                     font: Self.small, color: palette.secondary,
                     alignment: day == 0 ? .left : day == 7 ? .right : .center)
        }
        for marker in resetMarkers(at: now, width: bounds.width) {
            let y = baseY - 8 - CGFloat(marker.tier * 9)
            let color = marker.group.markerColor(palette)
            CockpitDraw.roundTick(from: NSPoint(x: marker.x, y: y), to: NSPoint(x: marker.x, y: baseY),
                                  width: 0.6, color: color.withAlphaComponent(0.45))
            let mark = NSRect(x: marker.x - 3.5, y: y - 3.5, width: 7, height: 7)
            palette.plate.setFill()
            NSBezierPath(ovalIn: mark.insetBy(dx: -1, dy: -1)).fill()
            drawMark(marker.group, in: mark, palette: palette)
        }
    }

    private func drawMark(_ group: Group, in rect: NSRect, palette: DocksidePalette) {
        if let icon = group.icon, let image = BubblePanel.AccountIcon.images[icon] {
            if let tint = group.iconTint(palette) {
                SparkDrawing.drawTinted(image, in: rect, color: tint)
            } else {
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        } else {
            group.markerColor(palette).setFill()
            NSBezierPath(ovalIn: rect).fill()
        }
    }

    private func drawSpark(_ status: SparkStatus, in rect: NSRect, now: Date, palette: DocksidePalette) {
        drawOverlayTile(rect, palette: palette)
        let x = rect.minX + 9
        let width = rect.width - 18
        let titleY = rect.minY + 9
        let color = palette.spark
        SparkDrawing.drawTinted(BubblePanel.AccountIcon.images[.spark],
                                in: NSRect(x: x, y: titleY + 1, width: 13, height: 13), color: color)
        drawText("Spark", in: NSRect(x: x + 19, y: titleY, width: width - 19, height: 16),
                 font: Self.medium, color: palette.primary)
        drawText(status.models.first ?? "Model unavailable",
                 in: NSRect(x: x, y: titleY + 19, width: width, height: 14), font: Self.small, color: palette.secondary)
        let extraModels = status.models.dropFirst().prefix(4)
        for (index, model) in extraModels.enumerated() {
            drawText(model, in: NSRect(x: x, y: titleY + 33 + CGFloat(index * 14), width: width, height: 14),
                     font: Self.small, color: palette.secondary)
        }
        let y = titleY + CGFloat(extraModels.count * 14)
        let live = isLive(status, at: now)
        let speed = status.speedText.map { "\($0) tok/s · \(live ? "live" : "last")" } ?? "tok/s unavailable"
        drawText(speed, in: NSRect(x: x, y: y + 36, width: width, height: 16),
                 font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold), color: palette.legible(color))
        let range = 0...max(1, sparkSamples.compactMap(\.value).max() ?? 0)
        drawMinuteChart(sparkSamples, now: now, range: range, in: NSRect(x: x, y: y + 57, width: width, height: 30),
                        color: color, palette: palette, flipped: true)
        drawText("Last 60 seconds", in: NSRect(x: x, y: y + 89, width: width, height: 14),
                 font: Self.small, color: palette.secondary)
        let displayed = min(status.lanesTotal, 16)
        let owned = min(status.lanesOurs, displayed)
        let laneWidth = (width - CGFloat(displayed - 1) * 2) / CGFloat(displayed)
        for lane in 0..<displayed {
            let available = status.reachable && !status.isStale(at: now)
            let fill = lane < status.running && available ? color : lane < owned ? palette.ghost(color) : palette.track
            let frame = NSRect(x: x + CGFloat(lane) * (laneWidth + 2), y: y + 109, width: laneWidth, height: 9)
            fill.setFill()
            NSBezierPath(roundedRect: frame, xRadius: 2, yRadius: 2).fill()
        }
        let lanes = "\(status.stateText(at: now)) · \(status.waiting) waiting"
        drawText(lanes, in: NSRect(x: x, y: y + 123, width: width, height: 14),
                 font: Self.small, color: palette.secondary)
        let ours = min(status.lanesOurs, status.lanesTotal)
        drawText("\(ours) owned · \(status.lanesTotal - ours) shared",
                 in: NSRect(x: x, y: y + 138, width: width, height: 14), font: Self.small, color: palette.secondary)
    }

    private func isLive(_ status: SparkStatus, at now: Date) -> Bool {
        status.reachable && status.running > 0 && !status.isStale(at: now)
            && (status.tpsAt ?? status.checkedAt).map { SparkStatus.speedSampleAge.contains(now.timeIntervalSince($0)) } != false
    }

    private func resetText(_ reading: UsageReading, at now: Date) -> String? {
        guard reading.isCurrent(at: now), let date = reading.resetsAt else { return nil }
        return "Resets " + date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    private func paceText(_ reading: UsageReading, at now: Date) -> String? {
        guard let share = reading.share(at: now), let elapsed = reading.pace(at: now) else { return nil }
        let delta = Int(((share - elapsed) * 100).rounded())
        if delta == 0 { return "On pace" }
        return delta > 0 ? "+\(delta)% ahead" : "\(-delta)% under"
    }
}
