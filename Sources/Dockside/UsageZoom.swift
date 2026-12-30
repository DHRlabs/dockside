import AppKit

/// Click-to-zoom for the AI Usage overlay: every account tile, the Spark tile and every badge on the weekly
/// resets timeline opens a 644-point split-telemetry view (chart and windows on the left, a rail of detail
/// cards on the right). Esc, the "← All" button or hiding the overlay returns to the overview.
extension UsageOverlayView {
    enum Zoom: Equatable {
        case account(String)
        case spark
    }

    enum Hover: Equatable {
        case tile(Zoom)
        case badge(Zoom)
        case back
        case config
    }

    struct Target {
        let zoom: Zoom
        let rect: NSRect
        let isBadge: Bool
    }

    typealias TipLine = TooltipLine

    struct Scrub {
        var lines: [TipLine]
        var x: CGFloat
        var dots: [(point: NSPoint, color: NSColor)]
    }

    static let zoomWidth: CGFloat = 644
    static let zoomBodyTop: CGFloat = 66
    static let zoomLeft: CGFloat = 376
    static let zoomColumnGap: CGFloat = 12
    static let zoomChartHeight: CGFloat = 206
    static let cardChrome: CGFloat = 34
    static let railRow: CGFloat = 17

    // MARK: Zoom state

    func isZoomAvailable(_ zoom: Zoom) -> Bool {
        switch zoom {
        case .account(let key): return groups.contains { $0.key == key }
        case .spark: return spark != nil
        }
    }

    /// Zooms into `target`; `origin` is the clicked tile or badge (in this view) the card grows from.
    func zoomTo(_ target: Zoom, from origin: NSRect? = nil, isBadge: Bool = false) {
        guard isZoomAvailable(target), zoom != target else { return }
        onZoomWillOpen?()
        zoomOpenedFromBadge = isBadge
        setZoom(target, origin: origin)
    }

    func exitZoom() {
        guard zoom != nil else { return }
        setZoom(nil, origin: nil)
    }

    /// Leaves the zoom without telling the owner or animating; used while the overlay hides.
    func resetZoom() {
        transition.cancel()
        zoomCanvas = nil
        zoomOpenedFromBadge = false
        guard zoom != nil else { return }
        applyZoom(nil)
    }

    private func setZoom(_ target: Zoom?, origin: NSRect?) {
        let leaving = zoom
        let preferBadge = target == nil ? zoomOpenedFromBadge : false
        transition.run(zoomingIn: target != nil, origin: { [self] in
            origin ?? tileRect(for: target ?? leaving, preferBadge: preferBadge)
        }, change: {
            applyZoom(target)
            onZoomChange?()
        })
        if target == nil { zoomOpenedFromBadge = false }
    }

    /// The overview tile or badge for `target`, read while the card shows the overview.
    private func tileRect(for target: Zoom?, preferBadge: Bool = false) -> NSRect? {
        guard let target, zoom == nil else { return nil }
        let targets = zoomTargets()
        if preferBadge, let badge = targets.first(where: { $0.zoom == target && $0.isBadge }) { return badge.rect }
        return targets.first { $0.zoom == target && !$0.isBadge }?.rect
    }

    private func applyZoom(_ target: Zoom?) {
        if target != nil, zoomCanvas == nil {
            zoomCanvas = frame.width > 0 && frame.height > 0 ? frame.size : fit(maxWidth: zoomWidthLimit)
        }
        zoom = target
        hoverTarget = nil
        scrub = nil
        configRect = nil
        let size = fit(maxWidth: zoomWidthLimit)
        if frame.size != size { setFrameSize(size) }
        needsDisplay = true
    }

    // MARK: Targets and pointer

    /// The clickable tiles, then the timeline badges, at the card's current size.
    func zoomTargets() -> [Target] {
        let now = self.now ?? Date()
        let layout = layout(width: bounds.width, at: now)
        var targets: [Target] = zip(groups, layout.tiles).map { Target(zoom: .account($0.key), rect: $1, isBadge: false) }
        if spark != nil, layout.tiles.count > groups.count, let rect = layout.tiles.last {
            targets.append(Target(zoom: .spark, rect: rect, isBadge: false))
        }
        if let strip = layout.timeline {
            let badges = resetBadges(now: now)
            let plan = Self.timelinePlan(stripWidth: strip.width, hours: badges.map(\.hours))
            let shift = Self.tierHeight * CGFloat(plan.tierCount - 1) + (plan.captionClash ? Self.captionClearance : 0)
            let axisY = strip.minY + 37 + shift
            for (index, badge) in badges.enumerated() {
                let center = NSPoint(x: strip.minX + plan.xs[index], y: axisY - 18 - Self.tierHeight * CGFloat(plan.tiers[index]))
                targets.append(Target(zoom: .account(badge.group.key),
                                      rect: NSRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20), isBadge: true))
            }
        }
        return targets
    }

    var backRect: NSRect {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        return NSRect(x: Self.padding, y: 13, width: ceil(textSize("← All", font: font).width) + 22, height: 24)
    }

    /// The pointer moved to `point` (in this view), or left the card when nil.
    func pointerMoved(to point: NSPoint?) {
        let before = (hoverTarget, scrub)
        defer {
            if before.0 != hoverTarget || before.1 != scrub { needsDisplay = true }
            (hoverTarget == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
        }
        guard let point else {
            hoverTarget = nil
            scrub = nil
            return
        }
        if let zoom {
            scrub = nil
            if backRect.contains(point) {
                hoverTarget = .back
            } else if let configRect, configRect.contains(point) {
                hoverTarget = .config
            } else {
                hoverTarget = nil
                if zoomChart(zoom).contains(point) { scrub = point }
            }
            return
        }
        scrub = nil
        let targets = zoomTargets()
        if let hit = targets.first(where: { $0.isBadge && $0.rect.insetBy(dx: -2, dy: -2).contains(point) }) {
            hoverTarget = .badge(hit.zoom)
        } else if let hit = targets.first(where: { !$0.isBadge && $0.rect.contains(point) }) {
            hoverTarget = .tile(hit.zoom)
        } else {
            hoverTarget = nil
        }
    }

    /// A click at `point`: a tile or badge zooms in; "← All" zooms out; the lanes pill opens Settings.
    func click(at point: NSPoint) {
        if zoom != nil {
            if backRect.contains(point) { exitZoom() }
            else if let configRect, configRect.contains(point) { onOpenSettings?() }
            return
        }
        let targets = zoomTargets()
        if let hit = targets.first(where: { $0.isBadge && $0.rect.insetBy(dx: -2, dy: -2).contains(point) })
            ?? targets.first(where: { !$0.isBadge && $0.rect.contains(point) }) {
            zoomTo(hit.zoom, from: hit.rect, isBadge: hit.isBadge)
        }
    }

    func drawTileHover(_ rect: NSRect, palette: DocksidePalette) {
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        palette.buttonHighlight.setFill()
        path.fill()
        stroke(path, color: palette.secondary.withAlphaComponent(0.55), width: 1)
    }

    func drawBadgeHover(_ rect: NSRect, palette: DocksidePalette) {
        stroke(NSBezierPath(ovalIn: rect.insetBy(dx: -2, dy: -2)), color: palette.primary.withAlphaComponent(0.6), width: 1.5)
    }

    // MARK: Size

    /// The zoom's size: its own content, but never smaller than the overview it opened from, so the panel keeps its
    /// size and place and only the card inside it changes.
    func zoomSize(_ zoom: Zoom, maxWidth: CGFloat) -> NSSize {
        let natural = zoomNaturalSize(zoom, maxWidth: maxWidth)
        guard let canvas = zoomCanvas else { return natural }
        return NSSize(width: min(maxWidth, max(natural.width, canvas.width)),
                      height: max(natural.height, min(canvas.height, zoomHeightLimit)))
    }

    /// The panel's visible height: the overview's own height, clamped to the screen, kept while open.
    func viewportHeight(maxHeight: CGFloat) -> CGFloat {
        if let zoomCanvas { return min(zoomCanvas.height, maxHeight) }
        return min(frame.height, maxHeight)
    }

    private func zoomNaturalSize(_ zoom: Zoom, maxWidth: CGFloat) -> NSSize {
        let now = self.now ?? Date()
        let left: CGFloat, rail: CGFloat
        switch zoom {
        case .account(let key):
            guard let group = groups.first(where: { $0.key == key }) else { return NSSize(width: Self.zoomWidth, height: 120) }
            left = accountLeftHeight(group)
            rail = Self.railHeight(accountCards(group, now: now, palette: docksidePalette))
        case .spark:
            guard let spark else { return NSSize(width: Self.zoomWidth, height: 120) }
            left = sparkLeftHeight(spark, now: now)
            rail = Self.railHeight(sparkCards(spark, now: now, palette: docksidePalette))
        }
        return NSSize(width: min(maxWidth, Self.zoomWidth), height: Self.zoomBodyTop + max(left, rail) + Self.zoomBottom)
    }

    /// Space under the body for the footer line.
    static let zoomBottom: CGFloat = 38

    /// Body height the current canvas gives the zoom, below the header and above the footer.
    private var zoomBodyHeight: CGFloat { max(0, bounds.height - Self.zoomBodyTop - Self.zoomBottom) }

    private func zoomLeftHeight(_ zoom: Zoom) -> CGFloat {
        let now = self.now ?? Date()
        switch zoom {
        case .account(let key): return groups.first { $0.key == key }.map(accountLeftHeight) ?? 0
        case .spark: return spark.map { sparkLeftHeight($0, now: now) } ?? 0
        }
    }

    /// The chart, stretched by whatever height the canvas has beyond the left column's own content.
    func zoomChart(_ zoom: Zoom) -> NSRect {
        let extra = max(0, zoomBodyHeight - zoomLeftHeight(zoom))
        return NSRect(x: Self.padding, y: Self.zoomBodyTop, width: Self.zoomLeft, height: Self.zoomChartHeight + extra)
    }

    // MARK: Text helpers

    static func axisLabel(_ minutes: Int) -> String { "−" + DocksideSettings.historyShort(minutes) }

    func sparkStateText(_ rawStatus: SparkStatus, at now: Date) -> String {
        let status = rawStatus.normalized(at: now)
        let lanes = SparkLanes(status, setting: sparkLanes, at: now)
        if status.reachable, lanes.lit > 0, !status.isStale(at: now) { return "\(lanes.lit)/\(lanes.shown) busy" }
        return status.stateText(at: now)
    }

    static func tokensText(_ tokens: Int) -> String {
        let value = Double(tokens)
        if value >= 1e9 { return String(format: "%.1fB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.1fM", value / 1e6) }
        if value >= 1e3 { return String(format: "%.1fK", value / 1e3) }
        return "\(tokens)"
    }

    static func agoText(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds) s ago" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        if seconds < 129_600 { return "\(seconds / 3600) h ago" }
        return "\(seconds / 86_400) d ago"
    }

    static func machineName(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }

    private static func weekday(_ date: Date) -> String { date.formatted(.dateTime.weekday(.abbreviated)) }
    private static func monthDay(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day()) }
    private static func clock(_ date: Date) -> String { date.formatted(.dateTime.hour().minute()) }
    private static func axisDay(_ date: Date) -> String { "\(weekday(date)) \(Calendar.current.component(.day, from: date))" }

    private struct Burn {
        let rate: Double
        let even: Double
        let aheadDays: Double
        let landing: String?
        let projectedPercent: Double?
    }

    private func burn(_ weekly: UsageReading, now: Date) -> Burn? {
        guard let used = weekly.share(at: now), let elapsed = weekly.pace(at: now), let duration = weekly.duration,
              elapsed > 0 else { return nil }
        let days = duration / 86400
        return Burn(rate: used * 100 / (elapsed * days), even: 100 / days, aheadDays: (used - elapsed) * days,
                    landing: landingText(weekly, at: now), projectedPercent: elapsed >= 0.02 ? used / elapsed * 100 : nil)
    }

    // MARK: Shared pieces

    private func drawBackButton(palette: DocksidePalette) {
        let rect = backRect
        (hoverTarget == .back ? palette.track : palette.ghostWhite).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
        line("← All", x: rect.minX, centerY: rect.midY, width: rect.width, font: .systemFont(ofSize: 11, weight: .semibold),
             color: palette.primary, alignment: .center)
    }

    @discardableResult
    private func drawBigValue(_ digits: String, unit: String, right: CGFloat, centerY: CGFloat, color: NSColor,
                              palette: DocksidePalette) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .bold)
        let unitFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let digitsWidth = ceil(textSize(digits, font: font).width)
        let unitWidth = ceil(textSize(unit, font: unitFont).width)
        line(unit, x: right - unitWidth, centerY: centerY + 3, width: unitWidth + 2, font: unitFont, color: palette.secondary)
        line(digits, x: right - unitWidth - 2 - digitsWidth, centerY: centerY, width: digitsWidth + 2, font: font, color: color)
        return right - unitWidth - 2 - digitsWidth
    }

    @discardableResult
    private func drawPill(_ text: String, x: CGFloat, centerY: CGFloat, height: CGFloat = 20, fill: NSColor, ink: NSColor,
                          font: NSFont = .systemFont(ofSize: 11, weight: .bold)) -> NSRect {
        let width = ceil(textSize(text, font: font).width) + 16
        let rect = NSRect(x: x, y: centerY - height / 2, width: width, height: height)
        fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
        line(text, x: rect.minX, centerY: rect.midY, width: width, font: font, color: ink, alignment: .center)
        return rect
    }

    private func drawSubtitleLine(bold: String, rest: String, y: CGFloat, maxWidth: CGFloat? = nil,
                                  palette: DocksidePalette) {
        let font = NSFont.systemFont(ofSize: 11.5)
        let boldFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let limit = maxWidth ?? (bounds.width - 2 * Self.padding)
        // The text after the model (the live rates while prefill runs) takes its room first; a long model name truncates.
        let restWidth = min(limit, ceil(textSize(rest, font: font).width) + 1)
        let boldWidth = min(max(0, limit - restWidth), ceil(textSize(bold, font: boldFont).width) + 1)
        line(bold, x: Self.padding, centerY: y, width: boldWidth, font: boldFont, color: palette.primary)
        line(rest, x: Self.padding + boldWidth, centerY: y, width: max(0, limit - boldWidth), font: font,
             color: palette.secondary)
    }

    private func drawFooter(_ text: String, exit: String, y: CGFloat, palette: DocksidePalette) {
        let pad = Self.padding
        let font = NSFont.systemFont(ofSize: 10)
        let exitWidth = ceil(textSize(exit, font: font).width)
        let key = "esc"
        let keyWidth = ceil(textSize(key, font: font).width) + 10
        let right = bounds.width - pad
        line(exit, x: right - exitWidth, centerY: y, width: exitWidth + 2, font: font, color: palette.tertiary)
        let box = NSRect(x: right - exitWidth - 4 - keyWidth, y: y - 7, width: keyWidth, height: 14)
        stroke(NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4), color: palette.border, width: 0.75)
        line(key, x: box.minX, centerY: box.midY, width: keyWidth, font: font, color: palette.tertiary, alignment: .center)
        line(text, x: pad, centerY: y, width: max(0, box.minX - pad - 10), font: font, color: palette.tertiary)
    }

    private func drawSeparator(y: CGFloat, x: CGFloat, width: CGFloat, palette: DocksidePalette) {
        stroke(segment(NSPoint(x: x, y: y), NSPoint(x: x + width, y: y)), color: palette.border, width: 0.5)
    }

    private func drawCap(_ text: String, trailing: String? = nil, x: CGFloat, y: CGFloat, width: CGFloat,
                         palette: DocksidePalette) {
        let caption = NSAttributedString(string: text.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold), .foregroundColor: palette.tertiary, .kern: 0.6])
        caption.draw(at: NSPoint(x: x, y: y))
        if let trailing {
            let room = max(0, width - ceil(caption.size().width) - 6)
            var font = NSFont.systemFont(ofSize: 10)
            while font.pointSize > 7.5, ceil(textSize(trailing, font: font).width) + 1 > room {
                font = .systemFont(ofSize: font.pointSize - 0.25)
            }
            let measured = min(room, ceil(textSize(trailing, font: font).width) + 1)
            line(trailing, x: x + width - measured, centerY: y + 6.5, width: measured, font: font,
                 color: palette.tertiary, alignment: .right)
        }
    }

    // MARK: Rail cards

    struct RailCard {
        let title: String
        let trailing: String?
        let body: CGFloat
        let draw: (NSRect) -> Void
    }

    static func railHeight(_ cards: [RailCard]) -> CGFloat {
        cards.reduce(0) { $0 + $1.body + cardChrome } + CGFloat(max(0, cards.count - 1)) * 8
    }

    /// The cards share any height the canvas has beyond their own, so the rail ends where the left column does.
    private func drawRail(_ cards: [RailCard], x: CGFloat, top: CGFloat, width: CGFloat, palette: DocksidePalette) {
        var y = top
        let slack = max(0, zoomBodyHeight - Self.railHeight(cards)) / CGFloat(max(1, cards.count))
        for card in cards {
            let rect = NSRect(x: x, y: y, width: width, height: card.body + Self.cardChrome + slack)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 10, yRadius: 10)
            palette.tile.setFill()
            path.fill()
            stroke(path, color: palette.border, width: 0.5)
            drawCap(card.title, trailing: card.trailing, x: rect.minX + 10, y: rect.minY + 8, width: rect.width - 20,
                    palette: palette)
            card.draw(NSRect(x: rect.minX + 10, y: rect.minY + 26, width: rect.width - 20, height: card.body))
            y = rect.maxY + 8
        }
    }

    private func keyValueCard(_ title: String, trailing: String? = nil, rows: [(String, String)],
                              palette: DocksidePalette) -> RailCard {
        RailCard(title: title, trailing: trailing, body: Self.railRow * CGFloat(rows.count)) { [self] rect in
            for (index, row) in rows.enumerated() {
                keyValue(row.0, row.1, in: NSRect(x: rect.minX, y: rect.minY + Self.railRow * CGFloat(index),
                                                  width: rect.width, height: Self.railRow), palette: palette)
            }
        }
    }

    private func keyValue(_ label: String, _ value: String, in row: NSRect, palette: DocksidePalette,
                          valueColor: NSColor? = nil) {
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let valueWidth = min(row.width * 0.72, ceil(textSize(value, font: valueFont).width) + 1)
        line(value, x: row.maxX - valueWidth, centerY: row.midY, width: valueWidth, font: valueFont,
             color: valueColor ?? palette.primary, alignment: .right)
        line(label, x: row.minX, centerY: row.midY, width: max(0, row.width - valueWidth - 6), font: .systemFont(ofSize: 11),
             color: palette.secondary)
    }

    // MARK: Account zoom

    private func accountLeftHeight(_ group: Group) -> CGFloat {
        let rows = [group.fiveHour, group.displayedWeekly(at: now ?? Date()), group.fable].compactMap { $0 }.count
        return 262 + CGFloat(max(1, rows)) * 21 + (group.fiveHour == nil ? 18 : 0)
    }

    private func accountCards(_ group: Group, now: Date, palette: DocksidePalette) -> [RailCard] {
        var cards: [RailCard] = []
        let weekly = group.weekly
        var pace: [(String, String)] = []
        if let weekly, let figures = burn(weekly, now: now) {
            pace.append(("Burn rate", String(format: "%.1f%%/day", figures.rate)))
            pace.append(("Even pace", String(format: "%.1f%%/day", figures.even)))
            if let ratio = group.telemetry?.headroomRatio { pace.append(("Headroom", String(format: "r %.2f", ratio))) }
            if let landing = figures.landing {
                pace.append(("Projected", landing))
            }
        } else {
            pace.append(("Weekly window", "none"))
            if let ratio = group.telemetry?.headroomRatio { pace.append(("Headroom", String(format: "r %.2f", ratio))) }
        }
        cards.append(keyValueCard("Pace", rows: pace, palette: palette))
        if let window = group.telemetry?.machineUsage?.sevenDay, !window.machines.isEmpty {
            cards.append(machinesCard(group, window: window, palette: palette))
        }
        if let guardInfo = group.telemetry?.drawGuard { cards.append(drawGuardCard(guardInfo, palette: palette)) }
        let resets = group.lead?.availableResets(at: now) ?? []
        if !resets.isEmpty {
            cards.append(RailCard(title: "Banked resets", trailing: nil, body: 16 * CGFloat(resets.count)) { [self] rect in
                for (index, reset) in resets.enumerated() {
                    line("↻ " + reset.expiryLine, x: rect.minX, centerY: rect.minY + 8 + 16 * CGFloat(index),
                         width: rect.width, font: .systemFont(ofSize: 10.5), color: palette.secondary)
                }
            })
        }
        if let history = group.telemetry?.machineUsage?.sevenDay?.history, !history.isEmpty {
            let recent = Array(history.prefix(4))
            cards.append(RailCard(title: "Past windows", trailing: nil, body: 16 * CGFloat(recent.count)) { [self] rect in
                for (index, past) in recent.enumerated() {
                    let date = past.startsAt.map(Self.monthDay) ?? "Earlier"
                    line("\(date) · \(safeInt(past.used.rounded(), limit: 100))% · \(Self.tokensText(past.tokens))", x: rect.minX,
                         centerY: rect.minY + 8 + 16 * CGFloat(index), width: rect.width, font: .systemFont(ofSize: 10.5),
                         color: palette.secondary)
                }
            })
        }
        return cards
    }

    private func machinesCard(_ group: Group, window: MachineWindow, palette: DocksidePalette) -> RailCard {
        let color = palette.provider(group.barProvider)
        let shades = [color, DocksidePalette.mix(color, .white, 0.45), DocksidePalette.mix(color, .black, 0.38)]
        let reserve = group.telemetry?.drawGuard?.reserve
        return RailCard(title: "Machines", trailing: Self.tokensText(window.tokens),
                        body: 14 + Self.railRow * CGFloat(window.machines.count)) { [self] rect in
            let bar = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 8)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: bar, xRadius: 4, yRadius: 4).addClip()
            palette.ghost(color).setFill()
            bar.fill()
            var x = bar.minX
            for (index, machine) in window.machines.enumerated() {
                let pct = machine.percent ?? window.used.map { machine.share * $0 } ?? 0
                let width = bar.width * CGFloat(min(100, max(0, pct))) / 100
                shades[index % 3].setFill()
                NSRect(x: x, y: bar.minY, width: max(0, width - (index < window.machines.count - 1 ? 1.5 : 0)),
                       height: bar.height).fill()
                x += width
            }
            if let reserve, reserve.isFinite, reserve > 0 {
                let startX = min(bar.maxX - 0.5, x + 1)
                let available = max(0, bar.maxX - 0.5 - startX)
                let width = min(available, max(0, bar.width * CGFloat(min(100, reserve)) / 100 - 1.5))
                if width > 2 {
                    let slot = NSRect(x: startX, y: bar.minY + 1, width: width, height: bar.height - 2)
                    stroke(NSBezierPath(roundedRect: slot, xRadius: 3, yRadius: 3), color: palette.primary.withAlphaComponent(0.7),
                           width: 1, dash: [2, 2])
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            for (index, machine) in window.machines.enumerated() {
                let centerY = rect.minY + 14 + Self.railRow * (CGFloat(index) + 0.5)
                shades[index % 3].setFill()
                NSBezierPath(roundedRect: NSRect(x: rect.minX, y: centerY - 4, width: 8, height: 8), xRadius: 2.5, yRadius: 2.5).fill()
                line(Self.machineName(machine.name), x: rect.minX + 13, centerY: centerY, width: 70,
                     font: .systemFont(ofSize: 10.5), color: palette.secondary)
                line(Self.tokensText(machine.tokens), x: rect.minX + 80, centerY: centerY, width: rect.width - 80 - 46,
                     font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: palette.secondary,
                     alignment: .right)
                let pctText = machine.percent.map { String(format: "%.1f%%", $0) } ?? "—"
                line(pctText, x: rect.maxX - 44, centerY: centerY, width: 44,
                     font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold), color: palette.primary,
                     alignment: .right)
            }
        }
    }

    private func drawGuardCard(_ info: DrawGuard, palette: DocksidePalette) -> RailCard {
        var rows: [(String, String)] = []
        if let reserve = info.reserve { rows.append(("Reserve", String(format: "%.1f%%", reserve))) }
        if !info.reserveFor.isEmpty { rows.append(("For", info.reserveFor.map(Self.machineName).joined(separator: ", "))) }
        if info.sweep, let left = info.hoursLeft {
            rows.append(("Last-day sweep", info.sweepHours.map { String(format: "%.1f of %.0f h", left, $0) }
                ?? String(format: "%.1f h left", left)))
        } else {
            rows.append(("Last-day sweep", info.sweep ? "on" : "off"))
        }
        return RailCard(title: "Draw guard", trailing: nil, body: Self.railRow * CGFloat(rows.count + 1)) { [self] rect in
            let center = rect.minY + Self.railRow / 2
            line("Status", x: rect.minX, centerY: center, width: 60, font: .systemFont(ofSize: 11), color: palette.secondary)
            let font = NSFont.systemFont(ofSize: 10.5, weight: .bold)
            let text = info.allowed ? "Allowed" : "Held"
            let width = ceil(textSize(text, font: font).width) + 14
            _ = drawPill(text, x: rect.maxX - width, centerY: center, height: 16,
                         fill: info.allowed ? palette.ghostWhite : palette.amber.withAlphaComponent(0.18),
                         ink: info.allowed ? palette.secondary : palette.amber, font: font)
            for (index, row) in rows.enumerated() {
                keyValue(row.0, row.1, in: NSRect(x: rect.minX, y: rect.minY + Self.railRow * CGFloat(index + 1),
                                                  width: rect.width, height: Self.railRow), palette: palette)
            }
        }
    }

    /// "Updated 3 min ago · source": the feed's age plus the time since this Dockside received it, so it keeps counting.
    func accountFooterText(_ group: Group, now: Date) -> String {
        let updated = group.telemetry?.age(at: now)
            ?? group.weekly?.observedAt.map { safeInt(now.timeIntervalSince($0)) }
        return ["Updated " + (updated.map(Self.agoText) ?? "recently"), group.telemetry?.source]
            .compactMap { $0 }.joined(separator: " · ")
    }

    func drawAccountZoom(_ group: Group, now: Date, palette: DocksidePalette) {
        let pad = Self.padding
        let weekly = group.weekly
        let color = palette.provider(group.barProvider)
        drawBackButton(palette: palette)
        var cursor = backRect.maxX + 10
        let box = NSRect(x: cursor, y: 17, width: 16, height: 16)
        if group.icon != nil {
            cursor += BubblePanel.drawGroupIcon(group, in: box, palette: palette, centered: false)
        } else {
            let tint = group.markerColor(palette)
            tint.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            line(String(group.name.prefix(1)).uppercased(), x: box.minX, centerY: box.midY, width: 16,
                 font: .systemFont(ofSize: 9.5, weight: .bold), color: tint, alignment: .center)
            cursor += 16
        }
        cursor += 8
        let nameFont = NSFont.systemFont(ofSize: 15, weight: .bold)
        let nameWidth = ceil(textSize(group.name, font: nameFont).width)
        line(group.name, x: cursor, centerY: 25, width: nameWidth + 2, font: nameFont, color: palette.primary)

        var right = bounds.width - pad
        if let title = group.telemetry?.verdictTitle {
            let caution = group.telemetry?.verdict?.lowercased() != "ok"
            let width = ceil(textSize(title, font: .systemFont(ofSize: 11, weight: .bold)).width) + 16
            _ = drawPill(title, x: right - width, centerY: 25, fill: caution ? palette.amber.withAlphaComponent(0.18) : palette.ghostWhite,
                         ink: caution ? palette.amber : palette.secondary)
            right -= width + 10
        }
        if let weekly, weekly.share(at: now) != nil {
            _ = drawBigValue(String(format: "%.0f", weekly.used ?? 0), unit: "%", right: right, centerY: 25, color: palette.primary,
                             palette: palette)
        }

        if let weekly, let verdict = weekly.verdictLine(at: now) {
            var rest = ""
            if let landing = landingText(weekly, at: now) { rest += " → " + landing }
            if let figures = burn(weekly, now: now) {
                rest += String(format: " · %.1f d %@", abs(figures.aheadDays), figures.aheadDays >= 0 ? "ahead" : "behind")
            }
            if let reset = weekly.resetsAt {
                rest += " · week resets \(Self.dayTime.string(from: reset))" + (weekly.resetLine(at: now).map { " (\($0))" } ?? "")
            }
            drawSubtitleLine(bold: verdict, rest: rest, y: 50, palette: palette)
        } else {
            drawSubtitleLine(bold: weekly == nil ? "No weekly window" : "Waiting for a weekly reading", rest: "", y: 50,
                             palette: palette)
        }

        let top = Self.zoomBodyTop
        let chart = zoomChart(.account(group.key))
        drawAccountChart(group, in: chart, now: now, color: color, palette: palette)
        drawChartLegend(group, y: chart.maxY + 12, color: color, palette: palette)

        var y = chart.maxY + 30
        drawSeparator(y: y, x: pad, width: Self.zoomLeft, palette: palette)
        drawCap("Windows", trailing: "countdown · local reset", x: pad, y: y + 8, width: Self.zoomLeft, palette: palette)
        y += 26
        let rows: [(String, UsageReading?, NSColor)] = [
            ("5h", group.fiveHour, palette.fiveHour(group.barProvider)),
            ("Week", group.displayedWeekly(at: now), color),
            ("Fable", group.fable, palette.fable)]
        for (label, reading, tint) in rows {
            guard let reading else { continue }
            drawLedgerRow(label, reading, color: tint, in: NSRect(x: pad, y: y, width: Self.zoomLeft, height: 21), now: now,
                          palette: palette)
            y += 21
        }
        if group.fiveHour == nil {
            line("No 5h window in this feed", x: pad, centerY: y + 9, width: Self.zoomLeft, font: .systemFont(ofSize: 10.5),
                 color: palette.secondary)
        }

        let railX = pad + Self.zoomLeft + Self.zoomColumnGap
        let cards = accountCards(group, now: now, palette: palette)
        drawRail(cards, x: railX, top: top, width: bounds.width - pad - railX, palette: palette)

        drawFooter(accountFooterText(group, now: now), exit: "back to all", y: bounds.height - 21, palette: palette)
        if let scrub, let tip = accountScrub(group, in: chart, at: scrub, now: now, palette: palette) {
            drawScrub(tip, in: chart, palette: palette)
        }
    }

    private func drawLedgerRow(_ label: String, _ reading: UsageReading, color: NSColor, in row: NSRect, now: Date,
                               palette: DocksidePalette) {
        let centerY = row.midY
        stroke(segment(NSPoint(x: row.minX, y: row.minY + 0.25), NSPoint(x: row.maxX, y: row.minY + 0.25)),
               color: palette.border, width: 0.5)
        line(label, x: row.minX, centerY: centerY, width: 34, font: .systemFont(ofSize: 11), color: palette.secondary)
        let bar = NSRect(x: row.minX + 40, y: centerY - (label == "Week" ? 3.5 : 2.5), width: 120, height: label == "Week" ? 7 : 5)
        drawBullet(reading, in: bar, color: color, now: now, palette: palette)
        line(reading.percentageText(at: now), x: bar.maxX + 6, centerY: centerY, width: 34, font: Self.percentFont,
             color: palette.primary, alignment: .right)
        var delta = ""
        if let used = reading.used, let pace = reading.pace(at: now) {
            let amount = safeInt(abs(used - pace * 100).rounded())
            delta = amount == 0 ? "·" : used >= pace * 100 ? "▲\(amount)" : "▼\(amount)"
        }
        line(delta, x: bar.maxX + 44, centerY: centerY, width: 30, font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
             color: palette.tertiary)
        let reset = reading.resetsAt.map { Calendar.current.isDate($0, inSameDayAs: now) ? Self.clock($0) : Self.dayTime.string(from: $0) } ?? ""
        let resetWidth: CGFloat = 78
        line(reset, x: row.maxX - resetWidth, centerY: centerY, width: resetWidth, font: Self.extraFont,
             color: palette.secondary, alignment: .right)
        line(reading.resetLine(at: now) ?? "", x: bar.maxX + 74, centerY: centerY, width: row.maxX - resetWidth - bar.maxX - 78,
             font: Self.extraFont, color: palette.secondary, alignment: .right)
    }

    private func drawChartLegend(_ group: Group, y: CGFloat, color: NSColor, palette: DocksidePalette) {
        var keys: [(String, [CGFloat], NSColor)] = [("usage", [], color), ("even pace", [3, 3], palette.secondary),
                                                    ("projected", [0.1, 3.4], color)]
        if group.fable != nil { keys.append(("Fable", [], palette.fable)) }
        var x = Self.padding
        let font = Self.smallFont
        for (name, dash, tint) in keys {
            stroke(segment(NSPoint(x: x + 1, y: y), NSPoint(x: x + 15, y: y)), color: tint, width: 1.8, dash: dash)
            let width = ceil(textSize(name, font: font).width)
            line(name, x: x + 20, centerY: y, width: width + 2, font: font, color: palette.tertiary)
            x += 20 + width + 12
        }
        line("hover to scrub", x: Self.padding + Self.zoomLeft - 110, centerY: y, width: 110, font: font, color: palette.tertiary,
             alignment: .right)
    }

    // MARK: Account chart

    private struct Plot {
        let x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat

        init(_ rect: NSRect, left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) {
            x0 = rect.minX + left
            x1 = rect.maxX - right
            y0 = rect.minY + top
            y1 = rect.maxY - bottom
        }

        func x(_ t: Double) -> CGFloat { x0 + CGFloat(t) * (x1 - x0) }
        func y(_ value: Double) -> CGFloat { y1 - CGFloat(value) * (y1 - y0) }
    }

    private func accountPlot(_ rect: NSRect) -> Plot { Plot(rect, left: 34, right: 10, top: 22, bottom: 20) }

    private func interpolate(_ points: [(Double, Double)], at t: Double) -> Double {
        guard let first = points.first, let last = points.last else { return 0 }
        if t <= first.0 { return first.1 }
        for (left, right) in zip(points, points.dropFirst()) where t <= right.0 {
            return right.0 == left.0 ? right.1 : left.1 + (right.1 - left.1) * (t - left.0) / (right.0 - left.0)
        }
        return last.1
    }

    private func drawAccountChart(_ group: Group, in rect: NSRect, now: Date, color: NSColor, palette: DocksidePalette) {
        let plot = accountPlot(rect)
        for value in [0.0, 0.25, 0.5, 0.75, 1] {
            let major = value.truncatingRemainder(dividingBy: 0.5) == 0
            stroke(segment(NSPoint(x: plot.x0, y: plot.y(value)), NSPoint(x: plot.x1, y: plot.y(value))), color: palette.border,
                   width: major ? 0.8 : 0.6, dash: major ? [] : [1, 3])
        }
        let axis = NSFont.systemFont(ofSize: 9, weight: .medium)
        for value in [0.0, 0.5, 1] {
            line("\(safeInt(value * 100))%", x: plot.x0 - 40, centerY: plot.y(value), width: 34, font: axis, color: palette.tertiary,
                 alignment: .right)
        }
        guard let weekly = group.weekly, let reset = weekly.resetsAt, let duration = weekly.duration,
              let elapsed = weekly.pace(at: now), let used = weekly.share(at: now) else { return }
        let start = reset.addingTimeInterval(-duration)
        let days = max(1, safeInt((duration / 86400).rounded(), limit: 400))
        for index in 0...days {
            let t = Double(index) / Double(days)
            let day = start.addingTimeInterval(Double(index) * 86400)
            if index > 0, index < days {
                stroke(segment(NSPoint(x: plot.x(t), y: plot.y0), NSPoint(x: plot.x(t), y: plot.y1)), color: palette.border,
                       width: 0.6, dash: [1, 3])
            }
            stroke(segment(NSPoint(x: plot.x(t), y: plot.y1), NSPoint(x: plot.x(t), y: plot.y1 + 3)), color: palette.border, width: 0.8)
            let label = Self.axisDay(day)
            switch index {
            case 0: line(label, x: plot.x(t), centerY: plot.y1 + 13, width: 60, font: axis, color: palette.tertiary)
            case days: line(label, x: plot.x(t) - 60, centerY: plot.y1 + 13, width: 60, font: axis, color: palette.tertiary,
                            alignment: .right)
            default: line(label, x: plot.x(t) - 30, centerY: plot.y1 + 13, width: 60, font: axis, color: palette.tertiary,
                          alignment: .center)
            }
        }
        stroke(segment(NSPoint(x: plot.x(0), y: plot.y(0)), NSPoint(x: plot.x(1), y: plot.y(1))),
               color: palette.secondary.withAlphaComponent(0.8), width: 1, dash: [3, 3])
        stroke(segment(NSPoint(x: plot.x(elapsed), y: plot.y0), NSPoint(x: plot.x(elapsed), y: plot.y1)),
               color: palette.secondary.withAlphaComponent(0.55), width: 0.8)
        let nowText = "now · " + Self.dayTime.string(from: now)
        let nowFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
        if elapsed > 0.5 {
            line(nowText, x: plot.x(elapsed) - 125, centerY: plot.y1 - 11, width: 120, font: nowFont, color: palette.secondary,
                 alignment: .right)
        } else {
            line(nowText, x: plot.x(elapsed) + 5, centerY: plot.y1 - 11, width: 120, font: nowFont, color: palette.secondary)
        }

        func path(_ points: [(Double, Double)]) -> NSBezierPath {
            let path = NSBezierPath()
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            for (index, point) in points.enumerated() {
                let target = NSPoint(x: plot.x(point.0), y: plot.y(point.1))
                if index == 0 { path.move(to: target) } else { path.line(to: target) }
            }
            return path
        }
        func fill(_ points: [(Double, Double)], alpha: CGFloat) {
            guard let first = points.first, let last = points.last, alpha > 0 else { return }
            let area = path(points)
            area.line(to: NSPoint(x: plot.x(last.0), y: plot.y(0)))
            area.line(to: NSPoint(x: plot.x(first.0), y: plot.y(0)))
            area.close()
            color.withAlphaComponent(alpha).setFill()
            area.fill()
        }
        func strokeCurve(_ curve: Curve, tint: NSColor, width: CGFloat) {
            if !curve.leadIn.isEmpty {
                stroke(path(curve.leadIn), color: tint.withAlphaComponent(0.35), width: 1.2, dash: [2, 3])
            }
            stroke(path(curve.measured), color: tint, width: width)
        }
        let usage = trajectoryCurve(group, fable: false, reading: weekly, elapsed: elapsed, endShare: used, weekDuration: duration)
        if usage.leadIn.isEmpty {
            fill(usage.measured, alpha: 0.16)
        } else {
            fill(usage.leadIn, alpha: 0.06)
            fill(usage.measured, alpha: 0.16)
        }
        var end: (Double, Double)?
        if elapsed > 0 {
            let projected = used / elapsed
            let target = projected >= 1 ? (elapsed / used, 1) : (1, projected)
            let span = hypot(plot.x(target.0) - plot.x(elapsed), plot.y(target.1) - plot.y(used))
            if target.0 >= elapsed, span >= 1.5 {
                end = target
                stroke(segment(NSPoint(x: plot.x(elapsed), y: plot.y(used)), NSPoint(x: plot.x(target.0), y: plot.y(target.1))),
                       color: color, width: 1.7, dash: [0.5, 3.4])
            }
        }
        if let fable = group.fable, let fableShare = fable.share(at: now) {
            let fableElapsed = fable.pace(at: now) ?? elapsed
            strokeCurve(trajectoryCurve(group, fable: true, reading: fable, elapsed: fableElapsed, endShare: fableShare,
                                        weekDuration: duration), tint: palette.fable, width: 1.5)
            palette.fable.setFill()
            NSBezierPath(ovalIn: NSRect(x: plot.x(fableElapsed) - 2.3, y: plot.y(fableShare) - 2.3, width: 4.6, height: 4.6)).fill()
        }
        strokeCurve(usage, tint: color, width: 2)
        let labelFont = NSFont.systemFont(ofSize: 9.5, weight: .bold)
        if let end {
            let ring = NSBezierPath(ovalIn: NSRect(x: plot.x(end.0) - 3, y: plot.y(end.1) - 3, width: 6, height: 6))
            palette.plate.setFill()
            ring.fill()
            stroke(ring, color: color, width: 1.4)
            if end.1 >= 1 {
                let text = "full " + (weekly.pace(at: now).map { _ in
                    Self.dayTime.string(from: start.addingTimeInterval(duration * end.0)) } ?? "")
                let tx = plot.x(end.0)
                if tx > plot.x1 - 90 {
                    line(text, x: tx - 150, centerY: plot.y0 - 8, width: 153, font: labelFont, color: color, alignment: .right)
                } else {
                    line(text, x: tx - 75, centerY: plot.y0 - 8, width: 150, font: labelFont, color: color, alignment: .center)
                }
            } else {
                line("lands \(safeInt((end.1 * 100).rounded()))%", x: plot.x(1) - 104, centerY: plot.y(end.1) - 9, width: 100,
                     font: labelFont, color: color, alignment: .right)
            }
        } else if used >= 1 {
            line("used up", x: plot.x(elapsed) - 80, centerY: plot.y0 - 8, width: 83, font: labelFont, color: color, alignment: .right)
        }
        let dot = NSBezierPath(ovalIn: NSRect(x: plot.x(elapsed) - 3.4, y: plot.y(used) - 3.4, width: 6.8, height: 6.8))
        color.setFill()
        dot.fill()
        stroke(dot, color: palette.primary, width: 1)
    }

    /// The tooltip for a pointer over the account chart: the time under it, the usage there (or that the feed
    /// had no reading yet, along the dashed lead-in), the even pace, the projection and Fable.
    func accountScrub(_ group: Group, in rect: NSRect, at point: NSPoint, now: Date, palette: DocksidePalette) -> Scrub? {
        let plot = accountPlot(rect)
        guard point.x >= plot.x0 - 1, point.x <= plot.x1 + 1, rect.contains(point),
              let weekly = group.weekly, let reset = weekly.resetsAt, let duration = weekly.duration,
              let elapsed = weekly.pace(at: now), let used = weekly.share(at: now) else { return nil }
        let t = Double(min(1, max(0, (point.x - plot.x0) / (plot.x1 - plot.x0))))
        let date = reset.addingTimeInterval(-duration).addingTimeInterval(t * duration)
        let color = palette.provider(group.barProvider)
        var lines = [TipLine(color: nil, label: "\(Self.weekday(date)) \(Self.monthDay(date)) · \(Self.clock(date))", value: nil)]
        var dots: [(point: NSPoint, color: NSColor)] = []
        let usage = trajectoryCurve(group, fable: false, reading: weekly, elapsed: elapsed, endShare: used, weekDuration: duration)
        let firstMeasured = usage.leadIn.isEmpty ? 0 : usage.leadIn[1].0
        if t <= elapsed {
            if t < firstMeasured {
                lines.append(TipLine(color: color, label: "Usage", value: "no reading yet"))
            } else {
                let value = interpolate(usage.measured, at: t)
                lines.append(TipLine(color: color, label: "Usage", value: "\(safeInt((value * 100).rounded()))%"))
                dots.append((NSPoint(x: plot.x(t), y: plot.y(value)), color))
            }
        } else if elapsed > 0 {
            let projected = used / elapsed * t
            if projected <= 1 {
                lines.append(TipLine(color: color, label: "Projected", value: "\(safeInt((projected * 100).rounded()))%"))
                dots.append((NSPoint(x: plot.x(t), y: plot.y(projected)), color))
            }
        }
        lines.append(TipLine(color: palette.secondary, label: "Even pace", value: "\(safeInt((t * 100).rounded()))%"))
        dots.append((NSPoint(x: plot.x(t), y: plot.y(t)), palette.secondary))
        if let fable = group.fable, let share = fable.share(at: now) {
            let fableElapsed = fable.pace(at: now) ?? elapsed
            if t <= fableElapsed {
                let curve = trajectoryCurve(group, fable: true, reading: fable, elapsed: fableElapsed, endShare: share,
                                            weekDuration: duration)
                let first = curve.leadIn.isEmpty ? 0 : curve.leadIn[1].0
                if t < first {
                    lines.append(TipLine(color: palette.fable, label: "Fable", value: "no reading yet"))
                } else {
                    let value = interpolate(curve.measured, at: t)
                    lines.append(TipLine(color: palette.fable, label: "Fable", value: "\(safeInt((value * 100).rounded()))%"))
                    dots.append((NSPoint(x: plot.x(t), y: plot.y(value)), palette.fable))
                }
            }
        }
        return Scrub(lines: lines, x: plot.x(t), dots: dots)
    }

    func scrubAvoidRange(_ scrub: Scrub) -> ClosedRange<CGFloat>? {
        guard let minX = scrub.dots.map(\.point.x).min(), let maxX = scrub.dots.map(\.point.x).max() else { return nil }
        return minX...maxX
    }

    func scrubAvoidYRange(_ scrub: Scrub) -> ClosedRange<CGFloat>? {
        guard let minY = scrub.dots.map(\.point.y).min(), let maxY = scrub.dots.map(\.point.y).max() else { return nil }
        return minY...maxY
    }

    func drawScrub(_ scrub: Scrub, in rect: NSRect, palette: DocksidePalette) {
        stroke(segment(NSPoint(x: scrub.x, y: rect.minY + 6), NSPoint(x: scrub.x, y: rect.maxY - 20)),
               color: palette.primary.withAlphaComponent(0.4), width: 0.8)
        for dot in scrub.dots {
            let circle = NSBezierPath(ovalIn: NSRect(x: dot.point.x - 3, y: dot.point.y - 3, width: 6, height: 6))
            dot.color.setFill()
            circle.fill()
            stroke(circle, color: palette.plate, width: 1)
        }
        drawChartTooltip(scrub.lines, at: scrub.x, avoiding: scrubAvoidRange(scrub),
                         avoidingY: scrubAvoidYRange(scrub), in: rect, palette: palette)
    }

    // MARK: Spark zoom

    struct SparkFigures {
        var last: Double?
        var lastAt: Date?
        var peak: Double
        var peakAt: Date?
        var average: Double
        var low: Double
    }

    func sparkFigures(now: Date) -> SparkFigures? {
        let window = TimeInterval(sparkMinutes * 60)
        // Decode speeds only: prefill never counts toward the peak, low or average.
        let valid = sparkSamples.compactMap { sample -> (at: Date, value: Double)? in
            guard let value = sample.value?.decode, value.isFinite, value > 0,
                  (0...window).contains(now.timeIntervalSince(sample.at)) else { return nil }
            return (sample.at, value)
        }
        guard let peak = valid.max(by: { $0.value < $1.value }) else { return nil }
        let peakValue = peak.value
        let values = valid.map(\.value)
        return SparkFigures(last: values.last, lastAt: valid.last?.at, peak: peakValue, peakAt: peak.at,
                            average: values.reduce(0, +) / Double(values.count), low: values.min() ?? peakValue)
    }

    private static func compactSpeed(_ value: Double) -> String {
        value >= 0.1 && abs(value - value.rounded()) < 0.05 ? String(format: "%.0f", value) : SparkStatus.speedString(value)
    }

    private func sparkPhaseChip(_ status: SparkStatus, at now: Date, palette: DocksidePalette)
        -> (text: String, fill: NSColor, ink: NSColor)? {
        guard status.reachable, !status.isStale(at: now) else {
            return (status.downWord(at: now).capitalized, palette.ghostWhite, palette.secondary)
        }
        guard let phase = status.effectivePhase(at: now) else { return nil }
        switch phase {
        case .decoding:
            let text = status.liveDecodeSpeed(at: now).map { "Decoding \(Self.compactSpeed($0)) now" } ?? "Decoding"
            return (text, palette.spark.withAlphaComponent(0.18), palette.legible(palette.spark))
        case .mixed:
            return (phase.label, palette.amber.withAlphaComponent(0.18), palette.legible(palette.amber))
        case .prefilling:
            return ("Prefilling", palette.amber.withAlphaComponent(0.18), palette.legible(palette.amber))
        case .idle:
            return ("Idle", palette.ghostWhite, palette.secondary)
        }
    }

    private func sparkHeadlineCaption(_ status: SparkStatus, headline: SparkStatus.Headline?, at now: Date) -> String {
        guard let headline else { return "" }
        guard let date = status.ageDate(of: headline, at: now) else { return headline.label }
        return "\(headline.label) · \(SparkStatus.longAge(of: date, at: now))"
    }

    /// The tallest decode plus prefill impact inside the chart's window.
    func sparkStackPeak(now: Date) -> Double {
        let window = TimeInterval(sparkMinutes * 60)
        return sparkSamples.filter { (0...window).contains(now.timeIntervalSince($0.at)) }
            .compactMap { $0.value?.total }.filter(\.isFinite).max() ?? 0
    }

    private func sparkTop(now: Date) -> Double {
        let peak = sparkStackPeak(now: now)
        return max(20, min(2_000_000, ceil((peak.isFinite ? peak : 0) * 1.15 / 20) * 20))
    }

    private func sparkLaneRows(_ lanes: SparkLanes) -> (columns: Int, rows: Int) {
        let columns = max(1, lanes.shown <= 6 ? lanes.shown : (lanes.shown + 1) / 2)
        return (columns, lanes.shown == 0 ? 0 : (lanes.shown + columns - 1) / columns)
    }

    private func sparkLeftHeight(_ status: SparkStatus, now: Date) -> CGFloat {
        let lanes = SparkLanes(status.normalized(at: now), setting: sparkLanes, at: now)
        let rows = sparkLaneRows(lanes).rows
        return 238 + CGFloat(rows) * 33 + 36 + (lanes.hiddenBusy > 0 ? 20 : 0)
    }

    private func sparkCards(_ rawStatus: SparkStatus, now: Date, palette: DocksidePalette) -> [RailCard] {
        let status = rawStatus.normalized(at: now)
        let live = isLive(status, at: now)
        let lanes = SparkLanes(status, setting: sparkLanes, at: now)
        let queued = lanes.extraWaiting
        let figures = sparkFigures(now: now)
        let window = DocksideSettings.historyShort(sparkMinutes)
        func tokens(_ value: Double?) -> String { value.map(SparkStatus.speedString) ?? "--" }
        func rate(_ value: Double) -> String { "\(SparkStatus.speedString(value)) tok/s" }
        let headline = status.headline(plottedAverage: figures?.average, plottedAt: figures?.lastAt)
        let native = status.hasActiveDecodeFields
        var throughputRows: [(String, String)] = [
            (headline?.label ?? (native ? "Avg decoding" : "Avg while running"), headline.map { rate($0.value) } ?? "--")
        ]
        if native {
            if let perLane = status.laneAverage { throughputRows.append(("Per lane", rate(perLane))) }
            throughputRows.append(contentsOf: status.prefillDetails.map { ($0.label, $0.value) })
            // While prefill runs, the header's line carries both live rates.
            if status.prefillLine(at: now) == nil {
                if let decode = status.liveDecodeSpeed(at: now) {
                    throughputRows.append(("Decode now", rate(decode)))
                } else if let at = status.lastActiveAt {
                    throughputRows.append(("Last decode", SparkStatus.longAge(of: at, at: now)))
                }
            }
        } else if live || headline?.source == .plottedAverage, let speed = status.tps ?? figures?.last, speed > 0 {
            throughputRows.append((live ? "Live" : "Last reading", rate(speed)))
        }
        throughputRows.append(("\(window) peak", tokens(figures?.peak)))
        // A Ladder's averages are the only averages shown; an older one leaves Dockside its own chart's.
        if !native { throughputRows.append(("\(window) chart avg", tokens(figures?.average))) }
        throughputRows.append(("\(window) low", tokens(figures?.low)))
        let samples: (count: Int?, word: String)? = switch headline?.source {
        case .cleanAverage: (status.cleanSamples, "samples")
        case .activeAverage: (status.activeSamples, "active")
        default: nil
        }
        let throughputTrailing: String? = if let samples, let count = samples.count, count > 0 {
            if let activeWindow = status.activeWindowSeconds, activeWindow > 0 {
                "\(count) \(samples.word) · \(SparkStatus.windowShort(activeWindow))"
            } else {
                "\(count) \(samples.word)"
            }
        } else if let headline, headline.isCarried, let at = headline.at {
            "last · \(SparkStatus.longAge(of: at, at: now))"
        } else {
            nil
        }
        var cards = [keyValueCard("Throughput", trailing: throughputTrailing, rows: throughputRows, palette: palette)]
        cards.append(RailCard(title: "Queue", trailing: nil, body: Self.railRow * 2) { [self] rect in
            keyValue("Busy", lanes.busyText, in: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: Self.railRow),
                     palette: palette)
            let center = rect.minY + Self.railRow * 1.5
            line("Queued", x: rect.minX, centerY: center, width: 60, font: .systemFont(ofSize: 11), color: palette.secondary)
            if queued > 0 {
                let width = SparkDrawing.pillWidth(queued, fontSize: 10.5, padding: 7)
                SparkDrawing.drawWaitingPill(queued, x: rect.maxX - width, centerY: center, height: 16, maxRight: rect.maxX + 1,
                                             fontSize: 10.5, radius: 8, palette: palette)
            } else {
                line(lanes.queuedText, x: rect.maxX - 40, centerY: center, width: 40, font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                     color: palette.primary, alignment: .right)
            }
        })
        let model = (status.models.first ?? "Model unavailable").replacingOccurrences(of: "-", with: "-\u{200B}")
        let modelFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let modelHeight = ceil((model as NSString).boundingRect(
            with: NSSize(width: 208, height: 200), options: [.usesLineFragmentOrigin], attributes: [.font: modelFont]).height)
        cards.append(RailCard(title: "Model", trailing: nil, body: modelHeight) { rect in
            (model as NSString).draw(in: rect, withAttributes: [.font: modelFont, .foregroundColor: palette.primary])
        })
        let reported = status.lanesTotal
        let ours = min(status.lanesOurs, reported)
        let mode = sparkLanes == 0 ? "Auto · \(lanes.shown) lanes" : "\(lanes.shown) lane\(lanes.shown == 1 ? "" : "s") · manual"
        cards.append(RailCard(title: "Lanes", trailing: nil, body: Self.railRow * 3 + 3) { [self] rect in
            let center = rect.minY + Self.railRow / 2 + 1
            line("Shown", x: rect.minX, centerY: center, width: 60, font: .systemFont(ofSize: 11), color: palette.secondary)
            let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            let width = ceil(textSize(mode, font: font).width) + 22
            let pill = NSRect(x: rect.maxX - width, y: center - 10, width: width, height: 20)
            (hoverTarget == .config ? palette.track : palette.ghostWhite).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 10, yRadius: 10).fill()
            line("⚙︎", x: pill.minX + 7, centerY: pill.midY, width: 12, font: font, color: palette.secondary)
            line(mode, x: pill.minX + 19, centerY: pill.midY, width: pill.width - 21, font: font, color: palette.primary)
            configRect = pill
            keyValue("Reported", "\(reported)", in: NSRect(x: rect.minX, y: rect.minY + Self.railRow + 3, width: rect.width,
                                                           height: Self.railRow), palette: palette)
            keyValue("Ours / shared", "\(ours) / \(reported - ours)", in: NSRect(x: rect.minX, y: rect.minY + Self.railRow * 2 + 3,
                                                                                width: rect.width, height: Self.railRow),
                     palette: palette)
        })
        return cards
    }

    func drawSparkZoom(_ rawStatus: SparkStatus, now: Date, palette: DocksidePalette) {
        let status = rawStatus.normalized(at: now)
        let pad = Self.padding
        let live = isLive(status, at: now)
        let lanes = SparkLanes(status, setting: sparkLanes, at: now)
        let queued = lanes.extraWaiting
        drawBackButton(palette: palette)
        var cursor = backRect.maxX + 10
        SparkDrawing.drawTinted(BubblePanel.AccountIcon.images[.spark], in: NSRect(x: cursor, y: 17, width: 16, height: 16),
                                color: palette.legible(palette.spark))
        cursor += 24
        let nameFont = NSFont.systemFont(ofSize: 15, weight: .bold)
        let nameWidth = ceil(textSize("Spark", font: nameFont).width)
        line("Spark", x: cursor, centerY: 25, width: nameWidth + 2, font: nameFont, color: palette.primary)
        cursor += nameWidth + 8
        let rightEdge = bounds.width - pad
        let figures = sparkFigures(now: now)
        let headline = status.headline(plottedAverage: figures?.average, plottedAt: figures?.lastAt)
        let bigLeft: CGFloat
        if let headline {
            bigLeft = drawBigValue(SparkStatus.speedString(headline.value), unit: " tok/s", right: rightEdge, centerY: 25,
                                   color: live && !headline.isCarried ? palette.primary : palette.secondary,
                                   palette: palette)
        } else {
            bigLeft = drawBigValue("--", unit: "", right: rightEdge, centerY: 25, color: palette.secondary, palette: palette)
        }
        if let chip = sparkPhaseChip(status, at: now, palette: palette) {
            let chipFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            let chipWidth = ceil(textSize(chip.text, font: chipFont).width) + 16
            if cursor + chipWidth <= bigLeft - 8 {
                let rect = drawPill(chip.text, x: cursor, centerY: 25, height: 18, fill: chip.fill, ink: chip.ink,
                                    font: chipFont)
                cursor = rect.maxX + 6
            }
        }
        if queued > 0 {
            SparkDrawing.drawWaitingPill(queued, x: cursor, centerY: 25, height: 16, maxRight: bigLeft - 8, fontSize: 10.5,
                                         radius: 5, palette: palette)
        }
        let rightCaption = sparkHeadlineCaption(status, headline: headline, at: now)
        let captionFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let captionWidth = rightCaption.isEmpty ? 0 : ceil(textSize(rightCaption, font: captionFont).width) + 2
        if !rightCaption.isEmpty {
            line(rightCaption, x: rightEdge - captionWidth, centerY: 50, width: captionWidth, font: captionFont,
                 color: palette.secondary, alignment: .right)
        }
        // While prefill runs, the line that explains the speed replaces busy and queued, which the lanes repeat.
        drawSubtitleLine(bold: status.shortModel ?? "Model unavailable",
                         rest: " · " + (status.prefillLine(at: now)
                                        ?? "\(sparkStateText(status, at: now)) · \(lanes.queuedText) queued"), y: 50,
                         maxWidth: bounds.width - 2 * pad - (captionWidth > 0 ? captionWidth + 10 : 0),
                         palette: palette)

        let top = Self.zoomBodyTop
        let chart = zoomChart(.spark)
        drawSparkChart(status, figures: figures, in: chart, live: live, now: now, palette: palette)

        var y = chart.maxY + 6
        drawSeparator(y: y, x: pad, width: Self.zoomLeft, palette: palette)
        drawCap("Lanes", trailing: "\(lanes.busyText) busy · \(lanes.queuedText) queued", x: pad, y: y + 8,
                width: Self.zoomLeft, palette: palette)
        y += 32
        let grid = sparkLaneRows(lanes)
        let gap: CGFloat = 3
        let boxWidth = (Self.zoomLeft - gap * CGFloat(grid.columns - 1)) / CGFloat(grid.columns)
        for lane in 0..<lanes.shown {
            let box = NSRect(x: pad + CGFloat(lane % grid.columns) * (boxWidth + gap),
                             y: y + CGFloat(lane / grid.columns) * 33, width: boxWidth, height: 30)
            let lit = lane < lanes.lit
            SparkDrawing.drawLane(box, radius: 7, known: lanes.known, lit: lit, palette: palette)
            let ink = lit ? SparkDrawing.pillInk(palette) : palette.secondary
            line("\(lane + 1)", x: box.minX + 7, centerY: box.minY + 10, width: box.width - 10,
                 font: .systemFont(ofSize: 11, weight: .bold), color: ink)
            line(!lanes.known ? "--" : lit ? "busy" : "idle", x: box.minX + 7, centerY: box.minY + 21, width: box.width - 10,
                 font: .systemFont(ofSize: 9.5), color: ink)
        }
        y += CGFloat(grid.rows) * 33 + 4
        drawQueue(lanes, y: y, palette: palette)
        if lanes.hiddenBusy > 0 {
            line("\(status.waiting) waiting on the Sparks plus \(lanes.hiddenBusy) busy past lane \(lanes.shown), because Settings shows \(lanes.shown) of \(lanes.reported).",
                 x: pad, centerY: y + 44, width: Self.zoomLeft, font: .systemFont(ofSize: 10), color: palette.tertiary)
        }

        let railX = pad + Self.zoomLeft + Self.zoomColumnGap
        let cards = sparkCards(status, now: now, palette: palette)
        drawRail(cards, x: railX, top: top, width: bounds.width - pad - railX, palette: palette)
        drawFooter(checkedText(status, at: now) + " · Sparks feed", exit: "back to all", y: bounds.height - 21, palette: palette)
        if let scrub, let tip = sparkScrub(status, figures: figures, in: chart, at: scrub, now: now, palette: palette) {
            drawScrub(tip, in: chart, palette: palette)
        }
    }

    /// How many numbered queue boxes fit between `startX` and `rightEdge`, and how many sessions the "+N more" label
    /// stands for. The boxes drawn plus the remainder always add up to `queued`.
    static func queueLayout(queued: Int, startX: CGFloat, rightEdge: CGFloat) -> (shown: Int, remaining: Int) {
        guard queued > 0 else { return (0, 0) }
        let step = queueBoxWidth + queueBoxGap
        let font = NSFont.systemFont(ofSize: 10.5)
        var shown = min(queued, queueBoxLimit)
        while shown > 0 {
            let end = startX + CGFloat(shown) * step - queueBoxGap
            let remaining = queued - shown
            let label = remaining > 0 ? 4 + ceil(textSize("+\(remaining) more", font: font).width) : 0
            if end + label <= rightEdge { break }
            shown -= 1
        }
        return (shown, queued - shown)
    }

    static let queueBoxWidth: CGFloat = 34
    static let queueBoxGap: CGFloat = 3
    static let queueBoxLimit = 8

    private func drawQueue(_ lanes: SparkLanes, y: CGFloat, palette: DocksidePalette) {
        let pad = Self.padding
        let queued = lanes.extraWaiting
        drawnQueue = nil
        guard queued > 0 else {
            line(lanes.known ? "No sessions waiting" : "Sessions waiting: --", x: pad, centerY: y + 15, width: Self.zoomLeft, font: .systemFont(ofSize: 10.5),
                 color: palette.tertiary)
            return
        }
        let big = NSFont.systemFont(ofSize: 15, weight: .heavy)
        let small = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let countText = "+\(queued)"
        let capWidth = ceil(textSize(countText, font: big).width) + 5 + ceil(textSize("waiting", font: small).width) + 22
        let cap = NSRect(x: pad, y: y, width: capWidth, height: 30)
        palette.spark.setFill()
        NSBezierPath(roundedRect: cap, xRadius: 15, yRadius: 15).fill()
        let ink = SparkDrawing.pillInk(palette)
        let countWidth = ceil(textSize(countText, font: big).width)
        line(countText, x: cap.minX + 11, centerY: cap.midY, width: countWidth + 2, font: big, color: ink)
        line("waiting", x: cap.minX + 11 + countWidth + 5, centerY: cap.midY + 1, width: 60, font: small, color: ink)
        var x = cap.maxX + Self.queueBoxGap
        let layout = Self.queueLayout(queued: queued, startX: x, rightEdge: pad + Self.zoomLeft)
        drawnQueue = layout
        for index in 0..<layout.shown {
            let box = NSRect(x: x, y: y, width: Self.queueBoxWidth, height: 30)
            stroke(NSBezierPath(roundedRect: box.insetBy(dx: 0.6, dy: 0.6), xRadius: 7, yRadius: 7),
                   color: palette.spark.withAlphaComponent(0.75), width: 1.25, dash: [3, 2])
            line("\(index + 1)", x: box.minX, centerY: box.midY, width: box.width, font: .systemFont(ofSize: 10.5, weight: .semibold),
                 color: palette.legible(palette.spark), alignment: .center)
            x = box.maxX + Self.queueBoxGap
        }
        if layout.remaining > 0 {
            let text = "+\(layout.remaining) more"
            let font = NSFont.systemFont(ofSize: 10.5)
            line(text, x: x + 1, centerY: cap.midY, width: ceil(textSize(text, font: font).width) + 4, font: font,
                 color: palette.tertiary)
        }
    }

    private func sparkPlot(_ rect: NSRect) -> Plot { Plot(rect, left: 34, right: 10, top: 16, bottom: 20) }

    private func drawSparkChart(_ status: SparkStatus, figures: SparkFigures?, in rect: NSRect, live: Bool, now: Date,
                                palette: DocksidePalette) {
        let plot = sparkPlot(rect)
        let top = sparkTop(now: now)
        let window = TimeInterval(sparkMinutes * 60)
        for step in 0...4 {
            let value = Double(step) / 4
            stroke(segment(NSPoint(x: plot.x0, y: plot.y(value)), NSPoint(x: plot.x1, y: plot.y(value))), color: palette.border,
                   width: step % 2 == 0 ? 0.8 : 0.6, dash: step % 2 == 0 ? [] : [1, 3])
        }
        let axis = NSFont.systemFont(ofSize: 9, weight: .medium)
        for step in [0, 2, 4] {
            let value = Double(step) / 4
            line(String(format: "%.0f", top * value), x: plot.x0 - 40, centerY: plot.y(value), width: 34, font: axis,
                 color: palette.tertiary, alignment: .right)
        }
        line("tok/s", x: plot.x0, centerY: plot.y0 - 10, width: 40, font: .systemFont(ofSize: 8.5, weight: .semibold),
             color: palette.tertiary, alignment: .left)
        func tick(_ fraction: Double) -> String { "−" + DocksideSettings.minutesShort(safeInt((Double(sparkMinutes) * fraction).rounded(), limit: 100_000)) }
        let ticks: [(Double, String)] = [(0, tick(1)), (1.0 / 3, tick(2.0 / 3)), (2.0 / 3, tick(1.0 / 3)), (1, "now")]
        for (index, tick) in ticks.enumerated() {
            let x = plot.x(tick.0)
            stroke(segment(NSPoint(x: x, y: plot.y1), NSPoint(x: x, y: plot.y1 + 3)), color: palette.border, width: 0.8)
            switch index {
            case 0: line(tick.1, x: x, centerY: plot.y1 + 13, width: 60, font: axis, color: palette.tertiary)
            case ticks.count - 1: line(tick.1, x: x - 60, centerY: plot.y1 + 13, width: 60, font: axis, color: palette.tertiary,
                                       alignment: .right)
            default: line(tick.1, x: x - 30, centerY: plot.y1 + 13, width: 60, font: axis, color: palette.tertiary, alignment: .center)
            }
        }
        drawSparkStackChart(sparkSamples, now: now, top: top,
                            in: NSRect(x: plot.x0, y: plot.y0, width: plot.x1 - plot.x0, height: plot.y1 - plot.y0),
                            decodeFill: status.hasActiveDecodeFields ? 0.22 : 0.15, palette: palette, window: window,
                            levels: [], gapAfter: status.hasActiveDecodeFields ? 90 : nil,
                            live: status.chartPoint(at: now) != nil)
        let active = sparkSamples.compactMap { sample -> (at: Date, point: SparkPoint)? in
            guard let point = sample.value, (0...window).contains(now.timeIntervalSince(sample.at)) else { return nil }
            return (sample.at, point)
        }
        guard !active.isEmpty else {
            line("No decoding samples in this window", x: plot.x0, centerY: plot.y(0.5), width: plot.x1 - plot.x0,
                 font: .systemFont(ofSize: 10.5), color: palette.tertiary, alignment: .center)
            return
        }
        func x(_ date: Date) -> CGFloat { plot.x1 - (plot.x1 - plot.x0) * CGFloat(now.timeIntervalSince(date) / window) }
        // The strip above the plot holds the legend, filled from the right.
        let legendFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
        var legendRight = plot.x1
        func legend(_ text: String, mark: ((NSRect) -> Void)? = nil) {
            let width = ceil(textSize(text, font: legendFont).width) + 2
            line(text, x: legendRight - width, centerY: plot.y0 - 7, width: width, font: legendFont,
                 color: palette.secondary, alignment: .right)
            legendRight -= width
            if let mark {
                mark(NSRect(x: legendRight - 16, y: plot.y0 - 10, width: 12, height: 6))
                legendRight -= 16
            }
            legendRight -= 10
        }
        // Only an older Ladder's chart carries an average of its own, the same one its headline shows.
        if !status.hasActiveDecodeFields, let figures {
            let y = plot.y(figures.average / top)
            stroke(segment(NSPoint(x: plot.x0, y: y), NSPoint(x: plot.x1, y: y)),
                   color: palette.secondary.withAlphaComponent(0.75), width: 1, dash: [4, 3])
            legend("chart avg \(SparkStatus.speedString(figures.average))") { [self] box in
                stroke(segment(NSPoint(x: box.minX, y: box.midY), NSPoint(x: box.maxX, y: box.midY)),
                       color: palette.secondary, width: 1, dash: [4, 3])
            }
        }
        if active.contains(where: { $0.point.prefill > 0 }) {
            legend("prefill (est.)") { box in
                palette.amber.setFill()
                NSBezierPath(roundedRect: NSRect(x: box.maxX - 7, y: box.midY - 3.5, width: 7, height: 7),
                             xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
        if let figures, let peakAt = figures.peakAt, let peak = active.first(where: { $0.at == peakAt }) {
            // On the green top edge; the label still reads the decode speed.
            let center = NSPoint(x: x(peakAt), y: plot.y(peak.point.total / top))
            let ring = NSBezierPath(ovalIn: NSRect(x: center.x - 3.2, y: center.y - 3.2, width: 6.4, height: 6.4))
            palette.plate.setFill()
            ring.fill()
            stroke(ring, color: palette.spark, width: 1.5)
            let label = "peak \(SparkStatus.speedString(figures.peak))"
            let alignment: NSTextAlignment = center.x < plot.x0 + 50 ? .left : center.x > plot.x1 - 50 ? .right : .center
            let labelX = alignment == .left ? center.x - 4 : alignment == .right ? center.x - 76 : center.x - 40
            line(label, x: labelX, centerY: center.y - 9, width: 80, font: .systemFont(ofSize: 9, weight: .bold),
                 color: palette.primary, alignment: alignment)
        }
        if let last = active.last {
            let decoding = last.point.decode > 0
            let center = NSPoint(x: x(last.at), y: plot.y(last.point.total / top))
            let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
            let current = decoding ? live : status.livePrefill(at: now) != nil
            (current ? (decoding ? palette.spark : palette.amber) : palette.secondary).setFill()
            dot.fill()
            stroke(dot, color: palette.primary, width: 1)
            // Keep a small prefill impact visible when the 8pt latest decode dot or baseline would otherwise hide it.
            if decoding, last.point.prefillImpact > 0 {
                let amberY = plot.y(last.point.prefillImpact / top)
                if plot.y1 - max(amberY, center.y + 4.5) < 2 {
                    let capY = min(plot.y1 - 2.2, amberY)
                    let capX = abs(capY - center.y) < 7 ? center.x - 6.5 : center.x
                    let cap = NSBezierPath(ovalIn: NSRect(x: capX - 2.2, y: capY - 2.2, width: 4.4, height: 4.4))
                    palette.amber.setFill()
                    cap.fill()
                }
            }
            if let label = sparkLastLegend(status, last: last.point, figures: figures, live: live, now: now) {
                // In the legend strip, where it can never print over the peak label.
                legend(label)
            }
        }
    }

    func sparkLastLegend(_ status: SparkStatus, last: SparkPoint, figures: SparkFigures?, live: Bool,
                         now: Date) -> String? {
        guard !live, let value = figures?.last else { return nil }
        let offline = !status.reachable || status.isStale(at: now)
        let state = status.hasActiveDecodeFields
            ? (offline ? status.downWord(at: now).capitalized : status.effectivePhase(at: now)?.label)
            : Optional(status.stateText(at: now))
        let prefix = last.decode > 0 ? "last" : "last decode"
        return ["\(prefix) \(SparkStatus.speedString(value))", state].compactMap { $0 }.joined(separator: " · ")
    }

    /// The tooltip for a pointer over the Spark chart: the time under it and the rates recorded there.
    func sparkScrub(_ status: SparkStatus, figures: SparkFigures?, in rect: NSRect, at point: NSPoint, now: Date,
                    palette: DocksidePalette) -> Scrub? {
        let plot = sparkPlot(rect)
        guard point.x >= plot.x0 - 1, point.x <= plot.x1 + 1, rect.contains(point) else { return nil }
        let window = TimeInterval(sparkMinutes * 60)
        let fraction = Double(min(1, max(0, (point.x - plot.x0) / (plot.x1 - plot.x0))))
        let age = window * (1 - fraction)
        let seconds = safeInt(age.rounded(), limit: 1e7)
        let label = seconds == 0 ? "now"
            : "−\(seconds / 60) min" + (seconds % 60 == 0 ? "" : " \(seconds % 60) s")
        var lines = [TipLine(color: nil, label: label, value: nil)]
        var dots: [(point: NSPoint, color: NSColor)] = []
        let top = sparkTop(now: now)
        let plotted = sparkSamples.filter { $0.value != nil && (0...window).contains(now.timeIntervalSince($0.at)) }
        let gaps = sparkSamples.filter { $0.value == nil }.map(\.at)
        let pointed = now.addingTimeInterval(-age)
        // A gap between the pointer and a sample, or under either, keeps that sample's rates out of the tooltip.
        let slop = 0.001
        let nearest = plotted.filter { sample in
            !gaps.contains { $0 >= min(sample.at, pointed) - slop && $0 <= max(sample.at, pointed) + slop }
        }.min { abs(now.timeIntervalSince($0.at) - age) < abs(now.timeIntervalSince($1.at) - age) }
        if let nearest, let sample = nearest.value, abs(now.timeIntervalSince(nearest.at) - age) <= 25 {
            let x = plot.x1 - (plot.x1 - plot.x0) * CGFloat(now.timeIntervalSince(nearest.at) / window)
            let greenY = sample.decode > 0 ? plot.y(sample.total / top) : nil
            let amberY = (sample.prefill > 0 && sample.prefillImpact > 0) ? plot.y(sample.prefillImpact / top) : nil
            let separateDots = greenY != nil && amberY != nil && abs((greenY ?? 0) - (amberY ?? 0)) < 6.5
            let greenX: CGFloat
            let amberX: CGFloat
            if separateDots {
                if x - 3.5 >= plot.x0 + 3.5 && x + 3.5 <= plot.x1 - 3.5 {
                    greenX = x - 3.5
                    amberX = x + 3.5
                } else if x - 3.5 < plot.x0 + 3.5 {
                    greenX = plot.x0 + 3.5
                    amberX = plot.x0 + 10.5
                } else {
                    greenX = plot.x1 - 10.5
                    amberX = plot.x1 - 3.5
                }
            } else {
                greenX = x
                amberX = x
            }
            if let greenY {
                lines.append(TipLine(color: palette.spark, label: "Decode",
                                     value: "\(SparkStatus.speedString(sample.decode)) tok/s"))
                dots.append((NSPoint(x: greenX, y: greenY), palette.spark))
            }
            if sample.prefill > 0 {
                lines.append(TipLine(color: palette.amber, label: "Prefill",
                                     value: "\(SparkStatus.speedString(sample.prefill)) tok/s"))
                if let amberY {
                    lines.append(TipLine(color: palette.amber.withAlphaComponent(0.55), label: "Impact (est.)",
                                         value: "~\(SparkStatus.speedString(sample.prefillImpact)) tok/s"))
                    dots.append((NSPoint(x: amberX, y: amberY), palette.amber))
                }
            }
        } else {
            lines.append(TipLine(color: nil, label: "No speed reading", value: nil))
        }
        if let headline = status.headline(plottedAverage: figures?.average, plottedAt: figures?.lastAt) {
            lines.append(TipLine(color: palette.secondary, label: headline.label,
                                 value: "\(SparkStatus.speedString(headline.value)) tok/s"))
            if let laneAverage = status.laneAverage {
                lines.append(TipLine(color: palette.tertiary, label: "Per lane",
                                     value: "\(SparkStatus.speedString(laneAverage)) tok/s"))
            }
            if let date = status.ageDate(of: headline, at: now) {
                lines.append(TipLine(color: palette.tertiary, label: "From", value: SparkStatus.longAge(of: date, at: now)))
            }
        }
        lines.append(contentsOf: status.prefillDetails.map {
            TipLine(color: palette.tertiary, label: $0.label, value: $0.value)
        })
        return Scrub(lines: lines, x: plot.x(fraction), dots: dots)
    }

    /// The tooltip lines a pointer at `point` shows over the current zoom's chart, for accessibility and checks.
    func scrubLines(at point: NSPoint) -> [String] {
        let now = self.now ?? Date()
        let palette = docksidePalette
        guard let zoom else { return [] }
        switch zoom {
        case .account(let key):
            guard let group = groups.first(where: { $0.key == key }) else { return [] }
            return accountScrub(group, in: zoomChart(zoom), at: point, now: now, palette: palette)?.lines.map(\.text) ?? []
        case .spark:
            guard let spark else { return [] }
            return sparkScrub(spark, figures: sparkFigures(now: now), in: zoomChart(zoom), at: point, now: now,
                              palette: palette)?.lines.map(\.text) ?? []
        }
    }

    func drawZoom(_ zoom: Zoom, now: Date, palette: DocksidePalette) {
        configRect = nil
        switch zoom {
        case .account(let key):
            if let group = groups.first(where: { $0.key == key }) { drawAccountZoom(group, now: now, palette: palette) }
        case .spark:
            if let spark { drawSparkZoom(spark, now: now, palette: palette) }
        }
    }
}
