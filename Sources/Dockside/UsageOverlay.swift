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
    /// Called after the card zooms in or out; the owner places the panel for the new size.
    var onZoomChange: (() -> Void)?
    private let escape = EscapeKeyMonitor()
    /// Where the overview was scrolled when a tile opened, so leaving the zoom puts the overview back exactly there.
    private var savedScrollOrigin: NSPoint?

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
        acceptsMouseMovedEvents = true
        card.onZoomChange = { [weak self] in self?.cardZoomChanged() }
        card.onZoomWillOpen = { [weak self] in self?.zoomWillOpen() }
    }

    /// A tile is about to open: remember where the overview is scrolled before the card changes size.
    private func zoomWillOpen() {
        savedScrollOrigin = scroll.contentView.bounds.origin
    }

    /// The zoomed detail opens at its top; leaving the zoom restores the overview's saved scroll position.
    private func cardZoomChanged() {
        let clip = scroll.contentView
        var origin = NSPoint.zero
        if card.zoom == nil, let saved = savedScrollOrigin {
            origin = NSPoint(x: 0, y: min(saved.y, max(0, card.frame.height - clip.bounds.height)))
            savedScrollOrigin = nil
        }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        updateEscape()
        onZoomChange?()
    }

    /// Esc leaves the zoom, watched only while the card is on screen and zoomed.
    private func updateEscape() {
        let wanted = isVisible && card.zoom != nil
        if wanted, !escape.isRunning {
            escape.start { [weak self] in self?.card.exitZoom() }
        } else if !wanted, escape.isRunning {
            escape.stop()
        }
    }

    var isWatchingEscape: Bool { escape.isRunning }
    var escapeInstallCount: Int { escape.installCount }
    /// The scroll view that holds the card, for the owner and the checks that scroll it.
    var scrollView: NSScrollView { scroll }

    func update(_ readings: [UsageReading], spark: SparkStatus?, sparkSamples: [MinuteSamples<Double?>.Sample],
                history: UsageHistory? = nil, feed: String? = nil, claudeOrganizationID: String? = nil) {
        card.history = history
        card.historyFeed = feed
        card.historyClaudeOrganizationID = claudeOrganizationID
        card.update(readings, spark: spark, sparkSamples: sparkSamples)
    }

    /// The panel's size: the overview's viewport. The zoomed card has the same width and the same viewport height,
    /// so zooming never moves or resizes the panel; a zoomed card taller than the viewport scrolls inside it.
    func size(maxWidth: CGFloat, maxHeight: CGFloat) -> NSSize {
        card.zoomWidthLimit = min(maxWidth, UsageOverlayView.zoomWidth)
        card.zoomHeightLimit = maxHeight
        let size = card.fit(maxWidth: maxWidth)
        if card.frame.size != size { card.setFrameSize(size) }
        let height = card.viewportHeight(maxHeight: maxHeight)
        scroll.hasVerticalScroller = size.height > height
        scroll.scrollerStyle = .overlay
        return NSSize(width: size.width, height: height)
    }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        backdrop.setTheme(theme)
        card.theme = theme
        card.needsDisplay = true
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    func show() {
        guard frame.height > 0 else { return }
        scroll.contentView.scroll(to: .zero)
        orderFrontRegardless()
        updateEscape()
    }

    func hide() { orderOut(nil) }

    /// Hiding always leaves the zoom, so the next hover opens on the overview.
    override func orderOut(_ sender: Any?) {
        card.resetZoom()
        savedScrollOrigin = nil
        escape.stop()
        super.orderOut(sender)
    }
}

@MainActor
private final class OverlayScrollView: NSScrollView {
    var onHover: ((Bool) -> Void)?

    /// Always keep overlay scrollers so enabling vertical scrolling on a zoomed card never steals 17pt from the viewport.
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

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
    typealias Group = BubblePanel.UsageGroup
    static let padding: CGFloat = 14
    static let gap: CGFloat = 8
    private static let inset: CGFloat = 10
    private static let chartHeight: CGFloat = 80
    private static let timelineHeight: CGFloat = 56
    private static let sparkTileHeight: CGFloat = 177
    static let week: TimeInterval = 7 * 86400
    /// A measured series that starts after this fraction of the window gets a dashed lead-in from the origin.
    static let leadInThreshold = 0.08

    var groups: [Group] = []
    var spark: SparkStatus?
    var sparkSamples: [MinuteSamples<Double?>.Sample] = []
    /// Sample times taken while prefill ran beside decoding.
    var sparkMixedTimes: Set<Date> = [] { didSet { if sparkMixedTimes != oldValue { needsDisplay = true } } }
    /// The queue boxes and "+N more" count the Spark zoom last drew, nil when nothing was queued.
    var drawnQueue: (shown: Int, remaining: Int)?
    var history: UsageHistory?
    /// The usage feed URL readings came from, if any; each reading's saved history is bound to where it came from.
    var historyFeed: String?
    var historyClaudeOrganizationID: String?
    var theme: DocksideTheme = .material
    var now: Date?
    /// The Spark Lanes setting (0 is Auto) and the Spark History length in minutes.
    var sparkLanes = 0 { didSet { if sparkLanes != oldValue { needsDisplay = true } } }
    var sparkMinutes = DocksideSettings.sparkHistoryDefault { didSet { if sparkMinutes != oldValue { needsDisplay = true } } }
    /// The tile, badge or detail the card is zoomed into; nil shows the overview.
    var zoom: Zoom?
    var onZoomChange: (() -> Void)?
    /// Called just before a tile opens, while the overview still has its size and scroll position.
    var onZoomWillOpen: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    /// The pointer over a clickable tile or button, and over a zoomed chart.
    var hoverTarget: Hover?
    var scrub: NSPoint?
    var configRect: NSRect?
    /// The overview's size when the zoom opened; kept while the panel stays open so live updates never shift it.
    var zoomCanvas: NSSize?
    /// True when the current zoom opened from a timeline badge, so zooming out returns to that badge.
    var zoomOpenedFromBadge = false
    /// The width limit the panel fits to (clamped to `zoomWidth` and the screen width).
    var zoomWidthLimit: CGFloat = UsageOverlayView.zoomWidth
    /// The tallest the zoomed canvas may be (the panel's visible height); a scrolling overview keeps the panel as it was.
    var zoomHeightLimit: CGFloat = .greatestFiniteMagnitude
    private(set) lazy var transition = ZoomTransition(view: self, cornerRadius: 14)
    override var isFlipped: Bool { true }

    func update(_ readings: [UsageReading], spark: SparkStatus?, sparkSamples: [MinuteSamples<Double?>.Sample]) {
        groups = BubblePanel.groups(readings)
        self.spark = spark
        self.sparkSamples = sparkSamples
        if let zoom, !isZoomAvailable(zoom) {
            transition.cancel()
            self.zoom = nil
            zoomOpenedFromBadge = false
            if window?.isVisible != true { zoomCanvas = nil }
            hoverTarget = nil
            scrub = nil
            onZoomChange?()
        }
        let now = self.now ?? Date()
        let accounts = groups.map { group in
            ([group.name] + group.readings.map { reading in
                [reading.hoverOnly ? "Fable" : reading.isFiveHour ? "5h" : "Weekly",
                 reading.percentageText(at: now), resetText(reading, at: now), paceText(reading, at: now)]
                    .compactMap { $0 }.joined(separator: " ")
            } + (group.lead?.availableResets(at: now).map(\.expiryLine) ?? [])).joined(separator: ", ")
        }
        let sparkText = spark.map { $0.normalized(at: now) }.map { status in
            let figures = sparkFigures(status, now: now)
            let model = SparkDrawing.accessibilityText(status, lanes: sparkLanes, at: now, includesSpeed: false)
            let speeds = SparkDrawing.spokenSpeeds(status, averageSpeed: figures?.average,
                                                   historyMinutes: sparkMinutes, at: now)
            let lanes = SparkLanes(status, setting: sparkLanes, at: now)
            let details = status.prefillDetails.map { "\($0.label.lowercased()) \($0.value)" }
            return ([model, "\(lanes.shown) lanes"] + speeds + details
                    + ["chart of the last \(DocksideSettings.historySpoken(sparkMinutes))"]).joined(separator: ", ")
        }
        setAccessibilityElement(true)
        setAccessibilityLabel("AI Usage")
        setAccessibilityValue((["Weekly reset timeline"] + accounts + [sparkText].compactMap { $0 }).joined(separator: ". "))
        needsDisplay = true
    }

    // MARK: Layout

    private func columns(for width: CGFloat) -> Int {
        max(1, min(groups.count + (spark == nil ? 0 : 1), 3, Int((width - 2 * Self.padding + Self.gap) / (200 + Self.gap))))
    }

    func fit(maxWidth: CGFloat) -> NSSize {
        if let zoom { return zoomSize(zoom, maxWidth: maxWidth) }
        let width = min(maxWidth, Self.zoomWidth)
        let height = layout(width: width, at: now ?? Date()).height
        let floor = zoomCanvas.map { min($0.height, zoomHeightLimit) } ?? 0
        return NSSize(width: width, height: max(height, floor))
    }

    struct Layout {
        var height: CGFloat
        var tiles: [NSRect]
        var timeline: NSRect?
    }

    /// The one legend definition that both header measurement and drawing read.
    private static let legend: [(key: String, dash: [CGFloat], color: KeyPath<DocksidePalette, NSColor>)] = [
        ("usage", [], \.primary), ("even pace", [3, 3], \.secondary), ("projected", [0.1, 3.4], \.primary),
        ("Fable", [], \.fable)]
    static let smallFont = NSFont.systemFont(ofSize: 10.5)
    static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let headerRow: CGFloat = 36
    private static let legendRow: CGFloat = 18

    private static func legendWidths() -> [CGFloat] {
        legend.map { 16 + 4 + ceil(textSize($0.key, font: smallFont).width) }
    }

    /// Title and subtitle share the first header row; the legend joins them when it fits and otherwise
    /// takes a compact second row.
    static func legendOnSecondRow(width: CGFloat) -> Bool {
        let titleEnd = padding + ceil(textSize("AI Usage", font: titleFont).width) + 8
            + ceil(textSize(subtitle, font: smallFont).width)
        let legendWidth = legendWidths().reduce(0, +) + 12 * CGFloat(legend.count - 1)
        return titleEnd + 16 + legendWidth > width - padding
    }

    static func headerHeight(width: CGFloat) -> CGFloat {
        headerRow + (legendOnSecondRow(width: width) ? legendRow : 0)
    }

    static let subtitle = "week so far vs even pace"

    private func expiryLines(for resets: [BankedReset], width: CGFloat) -> [String] {
        guard let first = resets.first else { return [] }
        var lines: [String] = []
        var line = ""
        func append(_ text: String, separator: String) {
            let candidate = line.isEmpty ? text : line + separator + text
            if !line.isEmpty, ceil(textSize(candidate, font: Self.smallFont).width) > width {
                lines.append(line)
                line = text
            } else {
                line = candidate
            }
        }
        for word in "↻ \(first.title) expires".split(separator: " ") {
            append(String(word), separator: " ")
        }
        for (index, reset) in resets.enumerated() {
            append(reset.expiryDateText, separator: index == 0 ? " " : ", ")
        }
        return lines + [line]
    }

    private func tileHeight(_ group: Group, width: CGFloat, at now: Date) -> CGFloat {
        let expiryCount = expiryLines(for: group.lead?.availableResets(at: now) ?? [], width: width).count
        let fableOrExpiryRows = group.fable == nil ? max(1, expiryCount) : 1 + expiryCount
        return 9 + 20 + 16 + Self.chartHeight
            + CGFloat(15 * ((group.fiveHour == nil ? 0 : 1) + fableOrExpiryRows)) + 14 + 8
    }

    func layout(width: CGFloat, at now: Date) -> Layout {
        let columns = columns(for: width)
        let pad = Self.padding, gap = Self.gap
        let cardWidth = (width - 2 * pad - CGFloat(columns - 1) * gap) / CGFloat(columns)
        var heights = groups.map { tileHeight($0, width: cardWidth - 2 * Self.inset, at: now) }
        if spark != nil { heights.append(Self.sparkTileHeight) }
        let header = Self.headerHeight(width: width)
        var y = header
        var tiles: [NSRect] = []
        for start in stride(from: 0, to: heights.count, by: columns) {
            let row = heights[start..<min(start + columns, heights.count)]
            let height = row.max() ?? 0
            for (column, _) in row.enumerated() {
                tiles.append(NSRect(x: pad + CGFloat(column) * (cardWidth + gap), y: y, width: cardWidth, height: height))
            }
            y += height + gap
        }
        if heights.isEmpty { return Layout(height: header + 26 + 12, tiles: [], timeline: nil) }
        guard !resetBadges(now: now).isEmpty else { return Layout(height: y - gap + 12, tiles: tiles, timeline: nil) }
        let timeline = NSRect(x: pad, y: y, width: width - 2 * pad,
                              height: Self.timelineHeight(width: width - 2 * pad,
                                                    hours: resetBadges(now: now).map(\.hours)))
        return Layout(height: timeline.maxY + 12, tiles: tiles, timeline: timeline)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard !transition.hidesLiveDrawing else { return }
        let now = self.now ?? Date()
        let palette = docksidePalette
        if let zoom {
            drawZoom(zoom, now: now, palette: palette)
            return
        }
        let layout = layout(width: bounds.width, at: now)
        drawHeader(palette: palette)
        for (group, rect) in zip(groups, layout.tiles) where needsToDraw(rect) {
            drawAccount(group, in: rect, now: now, palette: palette)
            if hoverTarget == .tile(.account(group.key)) { drawTileHover(rect, palette: palette) }
        }
        if let spark, layout.tiles.count > groups.count, let rect = layout.tiles.last {
            if dirtyRect.intersects(rect) {
                drawSpark(spark, in: rect, now: now, palette: palette)
                if hoverTarget == .tile(.spark) { drawTileHover(rect, palette: palette) }
            }
        } else if groups.isEmpty {
            drawText("Waiting for usage readings",
                     in: NSRect(x: Self.padding, y: Self.headerHeight(width: bounds.width) + 8, width: bounds.width - 2 * Self.padding, height: 18),
                     font: .systemFont(ofSize: 12, weight: .semibold), color: palette.secondary)
        }
        if let timeline = layout.timeline, needsToDraw(timeline) {
            drawTimeline(in: timeline, now: now, palette: palette)
            if case .badge(let target)? = hoverTarget,
               let badge = zoomTargets().first(where: { $0.isBadge && $0.zoom == target }) {
                drawBadgeHover(badge.rect, palette: palette)
            }
        }
    }

    // MARK: Pointer

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { pointerMoved(to: nil) }
    override func cursorUpdate(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseDown(with event: NSEvent) { click(at: convert(event.locationInWindow, from: nil)) }

    func line(_ text: String, x: CGFloat, centerY: CGFloat, width: CGFloat, font: NSFont, color: NSColor,
                      alignment: NSTextAlignment = .left) {
        let height = ceil(font.ascender - font.descender)
        drawText(text, in: NSRect(x: x, y: centerY - height / 2, width: width, height: height), font: font,
                 color: color, alignment: alignment)
    }

    func stroke(_ path: NSBezierPath, color: NSColor, width: CGFloat, dash: [CGFloat] = []) {
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
        color.setStroke()
        path.stroke()
    }

    func segment(_ from: NSPoint, _ to: NSPoint) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: from)
        path.line(to: to)
        return path
    }

    private func drawHeader(palette: DocksidePalette) {
        let pad = Self.padding, centerY: CGFloat = 20
        let titleWidth = ceil(textSize("AI Usage", font: Self.titleFont).width)
        line("AI Usage", x: pad, centerY: centerY, width: titleWidth + 2, font: Self.titleFont, color: palette.primary)
        let small = Self.smallFont
        let subtitleX = pad + titleWidth + 8
        line(Self.subtitle, x: subtitleX, centerY: centerY, width: bounds.width - pad - subtitleX, font: small,
             color: palette.secondary)
        let widths = Self.legendWidths()
        let secondRow = Self.legendOnSecondRow(width: bounds.width)
        let legendY = secondRow ? centerY + Self.legendRow : centerY
        var x = bounds.width - pad - widths.reduce(0, +) - 12 * CGFloat(Self.legend.count - 1)
        if secondRow { x = max(pad, x) }
        for (key, width) in zip(Self.legend, widths) {
            guard x + width <= bounds.width - pad + 0.5 else { break }
            stroke(segment(NSPoint(x: x + 1, y: legendY), NSPoint(x: x + 15, y: legendY)),
                   color: palette[keyPath: key.color], width: 1.8, dash: key.dash)
            line(key.key, x: x + 20, centerY: legendY, width: width - 20 + 2, font: small, color: palette.tertiary)
            x += width + 12
        }
    }

    private func bigNumber(_ digits: String, unit: String?, palette: DocksidePalette, color: NSColor? = nil)
        -> (text: NSAttributedString, font: NSFont) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold)
        let text = NSMutableAttributedString()
        for (index, character) in digits.enumerated() {
            let last = index == digits.count - 1 && unit != nil
            text.append(NSAttributedString(string: String(character), attributes: [
                .font: font, .foregroundColor: color ?? palette.primary, .kern: last ? 1.5 : -0.3]))
        }
        if let unit {
            text.append(NSAttributedString(string: unit, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: palette.secondary]))
        }
        return (text, font)
    }

    /// The tile's top row: icon, name, optional banked chip, and the big number on the right.
    private func drawTileHeader(icon: (Group?, NSImage?), name: String, banked: Int, digits: String, unit: String?,
                                in rect: NSRect, top: CGFloat, palette: DocksidePalette, dim: Bool = false,
                                waiting: Int = 0) {
        let x = rect.minX + Self.inset, right = rect.maxX - Self.inset
        let centerY = top + 10
        let big = bigNumber(digits, unit: unit, palette: palette, color: dim ? palette.secondary : nil)
        let bigSize = big.text.size()
        big.text.draw(at: NSPoint(x: right - bigSize.width, y: centerY + big.font.capHeight / 2 - big.font.ascender))
        var cursor = x
        let box = NSRect(x: x, y: top + 3, width: 14, height: 14)
        if let group = icon.0, group.icon != nil {
            cursor += BubblePanel.drawGroupIcon(group, in: box, palette: palette, centered: false)
        } else if let image = icon.1 {
            SparkDrawing.drawTinted(image, in: box, color: palette.legible(palette.spark))
            cursor += 14
        } else {
            let color = icon.0?.markerColor(palette) ?? palette.secondary
            color.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            line(String(name.prefix(1)).uppercased(), x: box.minX, centerY: box.midY, width: 14,
                 font: .systemFont(ofSize: 8.5, weight: .bold), color: color, alignment: .center)
            cursor += 14
        }
        cursor += 6
        let chipFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let chipText = "↻ \(banked)"
        let chipWidth = banked > 0 ? ceil(textSize(chipText, font: chipFont).width) + 12 : 0
        let nameFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let available = right - bigSize.width - 8 - cursor - (banked > 0 ? chipWidth + 6 : 0)
        let nameWidth = min(ceil(textSize(name, font: nameFont).width), max(0, available))
        line(name, x: cursor, centerY: centerY, width: nameWidth + 1, font: nameFont, color: palette.primary)
        if waiting > 0 {
            SparkDrawing.drawWaitingPill(waiting, x: cursor + nameWidth + 6, centerY: centerY, height: 16,
                                         maxRight: right - bigSize.width - 6, fontSize: 10.5, radius: 5,
                                         palette: palette)
        }
        if banked > 0 {
            let chip = NSRect(x: cursor + nameWidth + 6, y: centerY - 8, width: chipWidth, height: 16)
            palette.ghostWhite.setFill()
            NSBezierPath(roundedRect: chip, xRadius: 5, yRadius: 5).fill()
            line(chipText, x: chip.minX, centerY: chip.midY, width: chipWidth, font: chipFont,
                 color: palette.secondary, alignment: .center)
        }
    }

    func drawTile(_ rect: NSRect, palette: DocksidePalette) {
        palette.tile.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
    }

    private static let subtitleBoldFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)

    /// How a subtitle's width divides: the bold name takes what the regular-weight text after it leaves,
    /// so the state text always stays whole and the name alone is shortened with a native ellipsis.
    static func subtitleWidths(bold: String, rest: String, width: CGFloat) -> (name: CGFloat, rest: CGFloat) {
        let restWidth = min(width, rest.isEmpty ? 0 : ceil(textSize(rest, font: smallFont).width) + 1)
        let room = max(0, width - restWidth)
        let nameWidth = bold.isEmpty ? 0 : min(ceil(textSize(bold, font: subtitleBoldFont).width) + 1, room)
        return (nameWidth, restWidth)
    }

    private func drawSubtitle(bold: String, rest: String, in rect: NSRect, top: CGFloat, palette: DocksidePalette) {
        let font = Self.smallFont
        let height = ceil(font.ascender - font.descender)
        let x = rect.minX + Self.inset
        // The subtitle row sits between the header (20) and the chart (36), clear of a 100% chart marker.
        let y = top + 20 + (16 - height) / 2 - 0.5
        let widths = Self.subtitleWidths(bold: bold, rest: rest, width: rect.width - 2 * Self.inset)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        func draw(_ text: String, font: NSFont, color: NSColor, x: CGFloat, width: CGFloat) {
            guard width > 0, !text.isEmpty else { return }
            (text as NSString).draw(in: NSRect(x: x, y: y, width: width, height: height), withAttributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: style])
        }
        draw(bold, font: Self.subtitleBoldFont, color: palette.primary, x: x, width: widths.name)
        draw(rest, font: font, color: palette.secondary, x: x + widths.name, width: widths.rest)
    }

    private func drawAccount(_ group: Group, in rect: NSRect, now: Date, palette: DocksidePalette) {
        drawTile(rect, palette: palette)
        let top = rect.minY + 9
        let x = rect.minX + Self.inset
        let width = rect.width - 2 * Self.inset
        let weekly = group.weekly
        let share = weekly?.share(at: now)
        let digits = share == nil ? "--" : String(format: "%.0f", locale: .current, weekly?.used ?? 0)
        drawTileHeader(icon: (group, nil), name: group.name, banked: group.lead?.availableResets(at: now).count ?? 0,
                       digits: digits, unit: share == nil ? nil : "%", in: rect, top: top, palette: palette,
                       dim: share == nil)
        let verdict = weekly?.verdictLine(at: now)
        let landing = weekly.flatMap { landingText($0, at: now) }
        if verdict == nil && landing == nil {
            drawSubtitle(bold: "No weekly window", rest: "", in: rect, top: top, palette: palette)
        } else {
            drawSubtitle(bold: verdict ?? "", rest: landing.map { (verdict == nil ? "" : " → ") + $0 } ?? "",
                         in: rect, top: top, palette: palette)
        }
        let chart = NSRect(x: x, y: top + 36, width: width, height: Self.chartHeight)
        drawTrajectory(group, in: chart, now: now, palette: palette)

        var rowTop = chart.maxY
        if let fiveHour = group.fiveHour {
            drawBulletRow("5h", reading: fiveHour, color: palette.fiveHour(group.barProvider), x: x, width: width,
                          top: rowTop, extra: fiveHour.resetLine(at: now) ?? "", now: now, palette: palette)
            rowTop += 15
        }
        let resets = group.lead?.availableResets(at: now) ?? []
        var expiry = expiryLines(for: resets, width: width)
        if let fable = group.fable {
            drawBulletRow("Fable", reading: fable, color: palette.fable, x: x, width: width, top: rowTop,
                          extra: fablePaceText(fable, weekly: weekly, at: now), now: now, palette: palette)
            rowTop += 15
        } else if expiry.isEmpty {
            expiry = ["No Fable window"]
        }
        for text in expiry {
            line(text, x: x, centerY: rowTop + 7.5, width: width, font: Self.smallFont, color: palette.secondary)
            rowTop += 15
        }
        let reset = weekly.flatMap { resetFooter($0, at: now) } ?? "Weekly reset unavailable"
        line(reset, x: x, centerY: rowTop + 8, width: width, font: .systemFont(ofSize: 10), color: palette.tertiary)
    }

    static let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
    static let extraFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    /// Column positions inside a 5h or Fable row, from the row's left edge. The percent column holds a
    /// full "100%" and the note column its widest text, so neither truncates; the bar takes what is left.
    static func rowColumns(width: CGFloat, extra: String)
        -> (barX: CGFloat, barWidth: CGFloat, percentX: CGFloat, percentWidth: CGFloat, extraX: CGFloat,
            extraWidth: CGFloat) {
        let percentWidth = ceil(textSize("100%", font: percentFont).width) + 1
        let extraWidth = max(46, ceil(textSize(extra, font: extraFont).width) + 1)
        let barWidth = max(24, width - 35 - 5 - percentWidth - 5 - extraWidth)
        return (35, barWidth, 35 + barWidth + 5, percentWidth, width - extraWidth, extraWidth)
    }

    /// "▲34 pace" or "▼23 pace" against the Fable window's own even pace; the weekly pace only stands in
    /// when Fable reports no window of its own.
    func fablePaceText(_ fable: UsageReading, weekly: UsageReading?, at now: Date) -> String {
        guard let used = fable.used, fable.isCurrent(at: now),
              let pace = fable.pace(at: now) ?? weekly?.pace(at: now) else { return "" }
        let delta = Int(abs(used - pace * 100).rounded())
        return (delta == 0 ? "·" : used >= pace * 100 ? "▲\(delta)" : "▼\(delta)") + " pace"
    }

    /// "5h" or "Fable" row: label, bullet bar with its pace needle, bold percent, muted note.
    private func drawBulletRow(_ label: String, reading: UsageReading, color: NSColor, x: CGFloat, width: CGFloat,
                               top: CGFloat, extra: String, now: Date, palette: DocksidePalette) {
        let centerY = top + 7.5
        let small = NSFont.systemFont(ofSize: 10.5)
        line(label, x: x, centerY: centerY, width: 30, font: small, color: palette.secondary)
        let columns = Self.rowColumns(width: width, extra: extra)
        let bar = NSRect(x: x + columns.barX, y: centerY - 2.5, width: columns.barWidth, height: 5)
        drawBullet(reading, in: bar, color: color, now: now, palette: palette)
        line(reading.percentageText(at: now), x: x + columns.percentX, centerY: centerY, width: columns.percentWidth,
             font: Self.percentFont, color: palette.primary, alignment: .right)
        line(extra, x: x + columns.extraX, centerY: centerY, width: columns.extraWidth,
             font: Self.extraFont, color: palette.tertiary, alignment: .right)
    }

    func drawBullet(_ reading: UsageReading, in bar: NSRect, color: NSColor, now: Date, palette: DocksidePalette) {
        let path = CockpitDraw.themedBarPath(bar, theme: theme, scale: 1)
        let pace = reading.pace(at: now)
        CockpitDraw.fillUsageBar(bar, clip: path, share: reading.share(at: now) ?? 0, pace: pace, lit: color,
                                 ghost: palette.ghost(color), zone: palette.paceZone(color))
        guard let pace else { return }
        CockpitDraw.paceNeedle(x: bar.minX + min(bar.width - 1, max(1, bar.width * pace)), centerY: bar.midY,
                               height: 11, width: 2, palette: palette)
    }

    // MARK: Trajectory chart

    /// One series against its own window: the measured points, then the current reading at that window's
    /// elapsed time. A series that starts near the window start is solid from the left edge; one that
    /// starts later gets a faint dashed lead-in, so a week tracked only since midweek never looks like a
    /// ruler-straight solid line.
    struct Curve {
        var leadIn: [(Double, Double)]
        var measured: [(Double, Double)]
    }

    func trajectoryCurve(_ group: Group, fable: Bool, reading: UsageReading, elapsed: Double, endShare: Double,
                         weekDuration: TimeInterval) -> Curve {
        let saved = reading.resetsAt.flatMap { date in
            history?.points(account: group.key, fable: fable, resetsAt: date, duration: reading.duration ?? weekDuration,
                            source: UsageHistory.sourceID(historyFeed, fromFeed: reading.usesFeedHistory, account: group.key,
                                                          claudeOrganizationID: historyClaudeOrganizationID))
        } ?? []
        var measured = saved.filter { $0.x >= 0 && $0.x < elapsed }
        if let last = measured.last, last.x > 0, last.y == endShare,
           (elapsed - last.x) * (reading.duration ?? weekDuration) <= 1 {
            measured.removeLast()
        }
        measured.append((elapsed, endShare))
        let first = measured[0]
        if first.x == 0 { return Curve(leadIn: [], measured: measured) }
        if first.x <= Self.leadInThreshold {
            return Curve(leadIn: [], measured: [(0, 0)] + measured)
        }
        return Curve(leadIn: [(0, 0), first], measured: measured)
    }

    private func drawTrajectory(_ group: Group, in rect: NSRect, now: Date, palette: DocksidePalette) {
        let width = rect.width, plotTop: CGFloat = 5, plotHeight: CGFloat = 60
        func x(_ t: Double) -> CGFloat { rect.minX + CGFloat(t) * width }
        func y(_ v: Double) -> CGFloat { rect.minY + plotTop + plotHeight - CGFloat(v) * plotHeight }
        stroke(segment(NSPoint(x: rect.minX, y: y(1)), NSPoint(x: rect.maxX, y: y(1))), color: palette.border, width: 0.75)
        stroke(segment(NSPoint(x: rect.minX, y: y(0.5)), NSPoint(x: rect.maxX, y: y(0.5))), color: palette.border,
               width: 0.75, dash: [1, 3])
        stroke(segment(NSPoint(x: rect.minX, y: y(0)), NSPoint(x: rect.maxX, y: y(0))), color: palette.border, width: 0.75)
        guard let weekly = group.weekly, let reset = weekly.resetsAt, let duration = weekly.duration,
              let elapsed = weekly.pace(at: now), let used = weekly.share(at: now) else { return }
        let color = palette.provider(group.barProvider)
        let start = reset.addingTimeInterval(-duration)
        let letters = Array("SMTWTFS")
        for index in 0..<7 {
            let day = start.addingTimeInterval(Double(index) * 86400)
            let weekday = Calendar.current.component(.weekday, from: day) - 1
            line(String(letters[weekday]), x: x((Double(index) + 0.5) / 7) - 8, centerY: rect.minY + 72.5, width: 16,
                 font: .systemFont(ofSize: 8, weight: .medium), color: palette.tertiary, alignment: .center)
            if index > 0 {
                stroke(segment(NSPoint(x: x(Double(index) / 7), y: y(0)), NSPoint(x: x(Double(index) / 7), y: y(0) + 3)),
                       color: palette.border, width: 1)
            }
        }
        stroke(segment(NSPoint(x: x(0), y: y(0)), NSPoint(x: x(1), y: y(1))),
               color: palette.secondary.withAlphaComponent(0.8), width: 1, dash: [3, 3])
        stroke(segment(NSPoint(x: x(elapsed), y: rect.minY + plotTop), NSPoint(x: x(elapsed), y: rect.minY + plotTop + plotHeight)),
               color: palette.border, width: 0.75)

        func curve(fable: Bool, _ reading: UsageReading, elapsed: Double, endShare: Double) -> Curve {
            trajectoryCurve(group, fable: fable, reading: reading, elapsed: elapsed, endShare: endShare,
                            weekDuration: duration)
        }
        func path(_ points: [(Double, Double)]) -> NSBezierPath {
            let path = NSBezierPath()
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            for (index, point) in points.enumerated() {
                let target = NSPoint(x: x(point.0), y: y(point.1))
                if index == 0 { path.move(to: target) } else { path.line(to: target) }
            }
            return path
        }
        func fill(_ points: [(Double, Double)], alpha: CGFloat) {
            guard let first = points.first, let last = points.last, alpha > 0 else { return }
            let area = path(points)
            area.line(to: NSPoint(x: x(last.0), y: y(0)))
            area.line(to: NSPoint(x: x(first.0), y: y(0)))
            area.close()
            color.withAlphaComponent(alpha).setFill()
            area.fill()
        }
        func strokeCurve(_ curve: Curve, color: NSColor, width: CGFloat) {
            if !curve.leadIn.isEmpty {
                stroke(path(curve.leadIn), color: color.withAlphaComponent(0.35), width: 1.2, dash: [2, 3])
            }
            stroke(path(curve.measured), color: color, width: width)
        }
        let usage = curve(fable: false, weekly, elapsed: elapsed, endShare: used)
        if usage.leadIn.isEmpty {
            fill(usage.measured, alpha: 0.16)
        } else {
            fill(usage.leadIn, alpha: 0.06)
            fill(usage.measured, alpha: 0.16)
        }

        // The dotted projection draws whenever it spans at least a point on screen, so a very early, steep
        // slope that reaches 100% almost straight up still shows.
        var end: (Double, Double)?
        if elapsed > 0 {
            let projected = used / elapsed
            let target = projected >= 1 ? (elapsed / used, 1) : (1, projected)
            let span = hypot(x(target.0) - x(elapsed), y(target.1) - y(used))
            if target.0 >= elapsed, span >= 1.5 {
                end = target
                stroke(segment(NSPoint(x: x(elapsed), y: y(used)), NSPoint(x: x(target.0), y: y(target.1))),
                       color: color, width: 1.7, dash: [0.5, 3.4])
            }
        }
        if let fable = group.fable, let fableShare = fable.share(at: now) {
            // Fable runs on its own window, so its curve and current dot use that window's elapsed time.
            let fableElapsed = fable.pace(at: now) ?? elapsed
            strokeCurve(curve(fable: true, fable, elapsed: fableElapsed, endShare: fableShare), color: palette.fable,
                        width: 1.5)
            palette.fable.setFill()
            NSBezierPath(ovalIn: NSRect(x: x(fableElapsed) - 2.3, y: y(fableShare) - 2.3, width: 4.6, height: 4.6)).fill()
        }
        strokeCurve(usage, color: color, width: 2)
        if let end {
            let ring = NSBezierPath(ovalIn: NSRect(x: x(end.0) - 2.6, y: y(end.1) - 2.6, width: 5.2, height: 5.2))
            palette.plate.setFill()
            ring.fill()
            stroke(ring, color: color, width: 1.4)
        }
        let dot = NSBezierPath(ovalIn: NSRect(x: x(elapsed) - 3, y: y(used) - 3, width: 6, height: 6))
        color.setFill()
        dot.fill()
        stroke(dot, color: palette.primary, width: 1)
    }

    // MARK: Spark

    private func drawSpark(_ rawStatus: SparkStatus, in rect: NSRect, now: Date, palette: DocksidePalette) {
        let status = rawStatus.normalized(at: now)
        drawTile(rect, palette: palette)
        let top = rect.minY + 9
        let x = rect.minX + Self.inset
        let width = rect.width - 2 * Self.inset
        let live = isLive(status, at: now)
        let lanes = SparkLanes(status, setting: sparkLanes, at: now)
        let queued = lanes.extraWaiting
        let figures = sparkFigures(status, now: now)
        let headline = status.headline(plottedAverage: figures?.average)
        let avgText = headline.map { SparkStatus.speedString($0.value) }
        drawTileHeader(icon: (nil, BubblePanel.AccountIcon.images[.spark]), name: "Spark", banked: 0,
                       digits: avgText ?? "--", unit: avgText != nil ? "tok/s" : nil,
                       in: rect, top: top, palette: palette, dim: !live || headline?.isCarried == true,
                       waiting: queued)
        // The last average stays on screen, dimmed, while the Spark is offline, idle or prefilling.
        // While prefill runs, the line that explains the speed takes the model row.
        if let prefillLine = status.prefillLine(at: now) {
            var size: CGFloat = 10.5
            func font() -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: .semibold) }
            while size > 7.5, ceil(textSize(prefillLine, font: font()).width) > width { size -= 0.25 }
            line(prefillLine, x: x, centerY: top + 27.5, width: width, font: font(), color: palette.primary)
        } else {
            let rest = " · \(sparkStateText(status, at: now)) · \(lanes.queuedText) queued"
            drawSubtitle(bold: status.shortModel ?? "Model unavailable", rest: rest, in: rect, top: top, palette: palette)
        }

        let chart = NSRect(x: x, y: top + 36, width: width, height: Self.chartHeight)
        let plot = NSRect(x: chart.minX, y: chart.minY + 5, width: width, height: 60)
        let plotted = sparkSamples.filter { $0.value == nil || ($0.value ?? 0) > 0 }
        let peak = max(10, (plotted.compactMap(\.value).max() ?? 0) * 1.15)
        drawMinuteChart(plotted, now: now, range: 0...peak, in: plot, color: palette.spark, palette: palette,
                        flipped: true, window: TimeInterval(sparkMinutes * 60), levels: [0, 1],
                        gapAfter: status.hasActiveDecodeFields ? 90 : nil)
        drawMinuteMarks(plotted, at: sparkMixedTimes, now: now, range: 0...peak, in: plot, color: palette.amber,
                        fill: palette.plate, radius: 1.6, flipped: true, window: TimeInterval(sparkMinutes * 60))
        let label = NSFont.systemFont(ofSize: 8, weight: .medium)
        line(Self.axisLabel(sparkMinutes), x: chart.minX, centerY: chart.minY + 72.5, width: 50, font: label, color: palette.tertiary)
        line("tok/s", x: chart.midX - 25, centerY: chart.minY + 72.5, width: 50, font: label, color: palette.tertiary,
             alignment: .center)
        line("now", x: chart.maxX - 30, centerY: chart.minY + 72.5, width: 30, font: label, color: palette.tertiary,
             alignment: .right)

        let small = NSFont.systemFont(ofSize: 10.5)
        var rowTop = chart.maxY
        line("Lanes", x: x, centerY: rowTop + 7.5, width: 30, font: small, color: palette.secondary)
        SparkDrawing.drawLaneRow(status, lanes: lanes, in: NSRect(x: x + 35, y: rowTop + 3.5, width: width - 35, height: 8),
                                 gap: 3, rounded: theme == .glass || theme == .ticks, palette: palette)
        rowTop += 15
        let phase = status.effectivePhase(at: now)
        let phaseWord: String
        let dotColor: NSColor
        if !status.reachable || status.isStale(at: now) {
            phaseWord = status.downWord(at: now).capitalized
            dotColor = palette.secondary.withAlphaComponent(0.5)
        } else if let phase {
            phaseWord = phase.label
            switch phase {
            case .decoding: dotColor = palette.spark
            case .mixed, .prefilling: dotColor = palette.amber
            case .idle: dotColor = palette.secondary.withAlphaComponent(0.5)
            }
        } else {
            phaseWord = live ? "Decoding" : status.hasActiveDecodeFields ? "Phase unknown" : "last"
            dotColor = live ? palette.spark : palette.secondary.withAlphaComponent(0.5)
        }
        let wordWidth = ceil(textSize(phaseWord, font: small).width)
        let avgLabel = headline?.label ?? (status.hasActiveDecodeFields ? "Avg decoding" : "Avg while running")
        let labelWidth = max(0, width - wordWidth - 14)
        // An old average always shows its age: where the row is tight, the label around it shortens.
        var labels = [avgLabel]
        if let headline, let date = status.ageDate(of: headline, at: now) {
            let age = SparkStatus.shortAge(of: date, at: now)
            let short: String = switch headline.source {
            case .cleanAverage, .lastCleanAverage: "Decoding"
            case .activeAverage, .lastAverage: headline.allMixed ? "With prefill" : "All decode"
            case .plottedAverage: "Running"
            case .lastReading: "Last"
            }
            labels = ["\(avgLabel) · \(age) ago", "\(avgLabel) · \(age)", "\(short) · \(age)", "Avg · \(age)"]
        }
        var labelFont = small
        let fit = labels.first { ceil(textSize($0, font: labelFont).width) <= labelWidth } ?? labels[labels.count - 1]
        while labelFont.pointSize > 8, ceil(textSize(fit, font: labelFont).width) > labelWidth {
            labelFont = .systemFont(ofSize: labelFont.pointSize - 0.25)
        }
        line(fit, x: x, centerY: rowTop + 7.5, width: labelWidth, font: labelFont, color: palette.secondary)
        line(phaseWord, x: x + width - wordWidth, centerY: rowTop + 7.5, width: wordWidth + 2, font: small, color: palette.secondary)
        dotColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: x + width - wordWidth - 10, y: rowTop + 4.5, width: 6, height: 6)).fill()
        rowTop += 15
        let ours = min(status.lanesOurs, status.lanesTotal)
        let lanesNote = status.lanesTotal == 0 ? "No lanes reported" : "\(ours) ours · \(status.lanesTotal - ours) shared"
        var checked = checkedText(status, at: now)
        let footerFont = NSFont.systemFont(ofSize: 10)
        // A narrow tile drops the word "Checked" before it cuts the lane counts.
        if ceil(textSize(lanesNote, font: footerFont).width) + ceil(textSize(checked, font: footerFont).width) + 8 > width {
            checked = checked.replacingOccurrences(of: "Checked ", with: "")
        }
        let checkedWidth = ceil(textSize(checked, font: footerFont).width) + 2
        line(lanesNote, x: x, centerY: rowTop + 8, width: max(0, width - checkedWidth - 6), font: footerFont,
             color: palette.tertiary)
        line(checked, x: x + width - checkedWidth, centerY: rowTop + 8, width: checkedWidth, font: footerFont,
             color: palette.tertiary, alignment: .right)
    }

    func checkedText(_ status: SparkStatus, at now: Date) -> String {
        guard let checked = status.checkedAt else { return "Not checked yet" }
        let seconds = max(0, Int(now.timeIntervalSince(checked)))
        return seconds < 60 ? "Checked \(seconds) s ago" : "Checked \(seconds / 60) min ago"
    }

    // MARK: Weekly resets timeline

    func resetBadges(now: Date) -> [(group: Group, hours: Double)] {
        groups.compactMap { group in
            guard let reading = group.weekly, reading.isWeekly || reading.duration == Self.week, reading.isCurrent(at: now),
                  let reset = reading.resetsAt else { return nil }
            let hours = reset.timeIntervalSince(now) / 3600
            return (0...168).contains(hours) ? (group, hours) : nil
        }.sorted { $0.hours < $1.hours }
    }

    /// "now", then the real weekday of each of the next seven days.
    func timelineLabels(from now: Date) -> [String] {
        (0...7).map { $0 == 0 ? "now" : now.addingTimeInterval(Double($0) * 86400).formatted(.dateTime.weekday(.abbreviated)) }
    }

    /// Badges are 20 points wide; two on one tier need at least this much between their centers.
    static let badgeSpacing: CGFloat = 22
    static let tierHeight: CGFloat = 22
    /// Extra top margin that lifts the axis clear of the caption when a top-tier badge sits under it.
    static let captionClearance: CGFloat = 10

    private static func timelineCaption(_ palette: DocksidePalette?) -> NSAttributedString {
        NSAttributedString(string: "WEEKLY RESETS", attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: palette?.tertiary ?? NSColor.clear, .kern: 0.6])
    }

    /// Every badge sits at its true time on the axis. Badges that would touch on one tier stack on the next
    /// tier up, still at their own time, so every stem stays vertical.
    struct TimelinePlan {
        var xs: [CGFloat]
        var tiers: [Int]
        var tierCount: Int
        var captionClash: Bool
    }

    static func timelinePlan(stripWidth: CGFloat, hours: [Double]) -> TimelinePlan {
        let x0: CGFloat = 12, x1 = stripWidth - 12
        let xs = hours.map { min(x1, max(x0, x0 + (x1 - x0) * CGFloat($0 / 168))) }
        var tiers: [Int] = []
        for (index, x) in xs.enumerated() {
            var tier = 0
            while zip(xs[..<index], tiers).contains(where: { $0.1 == tier && abs($0.0 - x) < badgeSpacing }) { tier += 1 }
            tiers.append(tier)
        }
        let count = (tiers.max() ?? 0) + 1
        let captionLeft = stripWidth - timelineCaption(nil).size().width + 0.6
        let clash = zip(xs, tiers).contains { $0.1 == count - 1 && $0.0 + 10 > captionLeft - 4 }
        return TimelinePlan(xs: xs, tiers: tiers, tierCount: count, captionClash: clash)
    }

    static func timelineHeight(width: CGFloat, hours: [Double]) -> CGFloat {
        let plan = timelinePlan(stripWidth: width, hours: hours)
        return timelineHeight + tierHeight * CGFloat(plan.tierCount - 1) + (plan.captionClash ? captionClearance : 0)
    }

    private func drawTimeline(in strip: NSRect, now: Date, palette: DocksidePalette) {
        stroke(segment(NSPoint(x: strip.minX, y: strip.minY + 0.25), NSPoint(x: strip.maxX, y: strip.minY + 0.25)),
               color: palette.border, width: 0.5)
        let caption = Self.timelineCaption(palette)
        let captionLeft = strip.maxX - caption.size().width + 0.6
        caption.draw(at: NSPoint(x: captionLeft, y: strip.minY + 5))

        let badges = resetBadges(now: now)
        let plan = Self.timelinePlan(stripWidth: strip.width, hours: badges.map(\.hours))
        let shift = Self.tierHeight * CGFloat(plan.tierCount - 1) + (plan.captionClash ? Self.captionClearance : 0)
        let x0 = strip.minX + 12, x1 = strip.maxX - 12, axisY = strip.minY + 37 + shift
        func x(_ hours: Double) -> CGFloat { x0 + (x1 - x0) * CGFloat(hours / 168) }
        stroke(segment(NSPoint(x: x0, y: axisY), NSPoint(x: x1, y: axisY)), color: palette.border, width: 1)
        let font = NSFont.systemFont(ofSize: 8.5, weight: .medium)
        let labels = timelineLabels(from: now)
        for day in 0...7 {
            let tick = x(Double(day * 24))
            stroke(segment(NSPoint(x: tick, y: axisY - 3), NSPoint(x: tick, y: axisY + 3)), color: palette.border, width: 1)
            let label = labels[day]
            switch day {
            case 0: line(label, x: tick, centerY: axisY + 10.5, width: 40, font: font, color: palette.tertiary)
            case 7: line(label, x: tick - 40, centerY: axisY + 10.5, width: 40, font: font, color: palette.tertiary,
                         alignment: .right)
            default: line(label, x: tick - 20, centerY: axisY + 10.5, width: 40, font: font, color: palette.tertiary,
                          alignment: .center)
            }
        }

        // Stems first, so a stacked badge's stem runs down to the axis behind the badges below it.
        func centerY(_ index: Int) -> CGFloat { axisY - 18 - Self.tierHeight * CGFloat(plan.tiers[index]) }
        for index in badges.indices {
            let stemX = strip.minX + plan.xs[index]
            stroke(segment(NSPoint(x: stemX, y: axisY), NSPoint(x: stemX, y: centerY(index) + 10)),
                   color: palette.secondary, width: 1)
        }
        for (index, badge) in badges.enumerated() {
            let center = NSPoint(x: strip.minX + plan.xs[index], y: centerY(index))
            let circle = NSBezierPath(ovalIn: NSRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20))
            palette.tileSolid.setFill()
            circle.fill()
            stroke(NSBezierPath(ovalIn: NSRect(x: center.x - 10.375, y: center.y - 10.375, width: 20.75, height: 20.75)),
                   color: palette.border, width: 0.75)
            let box = NSRect(x: center.x - 5.5, y: center.y - 5.5, width: 11, height: 11)
            if badge.group.icon != nil {
                BubblePanel.drawGroupIcon(badge.group, in: box, palette: palette, centered: true)
            } else {
                badge.group.markerColor(palette).setFill()
                NSBezierPath(ovalIn: box.insetBy(dx: 1, dy: 1)).fill()
            }
        }
    }

    // MARK: Text

    func isLive(_ status: SparkStatus, at now: Date) -> Bool {
        status.isLiveDecoding(at: now)
    }

    static let dayHour = formatter("EEEj")
    static let dayTime = formatter("EEEjmm")

    static func formatter(_ template: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }

    /// "full Fri 8 PM" when use at its current pace reaches 100% before the reset, else "lands 62%".
    func landingText(_ reading: UsageReading, at now: Date) -> String? {
        guard let used = reading.share(at: now), let elapsed = reading.pace(at: now), elapsed >= 0.02,
              let reset = reading.resetsAt, let duration = reading.duration else { return nil }
        let projected = used / elapsed
        guard projected > 1 else { return "lands \(Int((projected * 100).rounded()))%" }
        let full = reset.addingTimeInterval(-duration).addingTimeInterval(duration * elapsed / used)
        return "full " + Self.dayHour.string(from: full)
    }

    func resetFooter(_ reading: UsageReading, at now: Date) -> String? {
        guard reading.isCurrent(at: now), let date = reading.resetsAt else { return nil }
        let at = Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(.dateTime.hour().minute()) : Self.dayTime.string(from: date)
        return "Week resets \(at)" + (reading.resetLine(at: now).map { " · \($0)" } ?? "")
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
