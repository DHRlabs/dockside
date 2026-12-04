import AppKit

@MainActor
final class BubblePanel: NSPanel {
    static let dockGap: CGFloat = 8
    // Picked to match the corner curvature of the 58-point Tahoe Dock plate.
    static let dockPlateCornerRadius: CGFloat = 15
    fileprivate static let meterGapRatio: CGFloat = 0.25
    fileprivate static let horizontalInsetRatio: CGFloat = 0.28
    fileprivate static let compactWidthCap: CGFloat = 216
    fileprivate static let compactCellWidth: CGFloat = 44
    // Dark-mode Dock plate calibration: black tint over regular glass.
    static let tintAlpha: CGFloat = 0.55
    // Measured black veil compensating for NSGlassEffectView's brighter black tint.
    static let darkGlassVeilAlpha: CGFloat = 0.70
    // A one-point inner rim, tuned against the Dock's lighter plate edge.
    static let glassRimAlpha: CGFloat = 0.22

    fileprivate struct MeterFonts {
        let name: NSFont
        let percent: NSFont
        let gap: CGFloat
        let lineHeight: CGFloat
    }

    fileprivate static func meterFonts(nameSize: CGFloat, percentSize: CGFloat,
                                       weight: NSFont.Weight = .bold) -> MeterFonts {
        let name = NSFont.systemFont(ofSize: nameSize, weight: .regular)
        let percent = NSFont.monospacedDigitSystemFont(ofSize: percentSize, weight: weight)
        let lineHeight = max(fontHeight(name), fontHeight(percent))
        return MeterFonts(name: name, percent: percent, gap: lineHeight * 0.25, lineHeight: lineHeight)
    }

    fileprivate static func meterTitleLineWidth(_ reading: UsageReading, at now: Date,
                                                 fonts: MeterFonts) -> CGFloat {
        let nameWidth = ceil(textSize(reading.label, font: fonts.name).width)
        let percentWidth = ceil(textSize(reading.percentageText(at: now), font: fonts.percent).width)
        guard let reset = reading.resetLine(at: now) else {
            return nameWidth + percentWidth + fonts.gap
        }
        return nameWidth + percentWidth + 2 * fonts.gap + ceil(textSize(reset, font: fonts.name).width)
    }

    /// The Fable reading of the same account, only for that account's weekly meter.
    fileprivate static func fableReading(for reading: UsageReading,
                                         in fable: [UsageReading]) -> UsageReading? {
        guard reading.isWeekly, let account = reading.account else { return nil }
        return fable.first { $0.account == account }
    }

    /// A half-height strip tucked into the space between the bar and the reset line.
    fileprivate static func fableSubBarRect(under bar: NSRect, dockHeight: CGFloat) -> NSRect {
        let height = bar.height / 2
        return NSRect(x: bar.minX, y: bar.minY - dockHeight * 0.015 - height,
                      width: bar.width, height: height)
    }

    fileprivate static func fittedMeterFonts(height: CGFloat, readings: [UsageReading],
                                             meterWidth: CGFloat) -> MeterFonts {
        let nameSize = max(6, height * 0.2)
        let percentSize = max(6, height * 0.22)
        func fonts(at scale: CGFloat) -> MeterFonts {
            meterFonts(nameSize: max(6, nameSize * scale), percentSize: max(6, percentSize * scale))
        }
        func fits(_ fonts: MeterFonts) -> Bool {
            let widestLabel = readings.map { ceil(textSize($0.label, font: fonts.name).width) }.max() ?? 0
            return widestLabel + ceil(textSize("100%", font: fonts.percent).width) + fonts.gap <= meterWidth
        }
        let initial = fonts(at: 1)
        guard !fits(initial) else { return initial }
        var low: CGFloat = 0
        var high: CGFloat = 1
        for _ in 0..<9 {
            let middle = (low + high) / 2
            if fits(fonts(at: middle)) { low = middle } else { high = middle }
        }
        return fonts(at: low)
    }

    fileprivate static func meterWidths(height: CGFloat, readings: [UsageReading])
        -> (natural: CGFloat, minimum: CGFloat, readableMinimum: CGFloat) {
        let nameSize = max(6, height * 0.2)
        let percentSize = max(6, height * 0.22)
        let fonts = meterFonts(nameSize: 6, percentSize: 6)
        let nameWidth = readings.map { ceil(textSize($0.label, font: fonts.name).width) }.max() ?? 0
        let minimum = nameWidth + ceil(textSize("100%", font: fonts.percent).width) + fonts.gap
        let readableNameSize = min(nameSize, max(7, ((nameSize - 2.9) * 10).rounded(.down) / 10))
        let shrink = nameSize - readableNameSize
        let readableFonts = meterFonts(nameSize: readableNameSize,
                                       percentSize: max(6, percentSize - shrink))
        let readableNameWidth = readings.map {
            ceil(textSize($0.label, font: readableFonts.name).width)
        }.max() ?? 0
        let readableMinimum = readableNameWidth
            + ceil(textSize("100%", font: readableFonts.percent).width) + readableFonts.gap
        return (max(height * 1.6, readableMinimum), minimum, readableMinimum)
    }

    fileprivate static func meterLayout(height: CGFloat, available: CGFloat, count: Int,
                                        naturalMeterWidth: CGFloat, minimumMeterWidth: CGFloat)
        -> (inset: CGFloat, gap: CGFloat, meterWidth: CGFloat, width: CGFloat)? {
        guard count > 0 else { return nil }
        let inset = height * horizontalInsetRatio
        let gap = height * meterGapRatio
        let meterWidth = min(naturalMeterWidth,
                             max(0, (available - 2 * inset - gap * CGFloat(count - 1)) / CGFloat(count)))
        guard naturalMeterWidth >= minimumMeterWidth,
              available >= normalMinimum(height: height, count: count, meterWidth: minimumMeterWidth) else { return nil }
        let width = 2 * inset + CGFloat(count) * meterWidth + CGFloat(count - 1) * gap
        return (inset, gap, meterWidth, min(available, width))
    }

    fileprivate static func normalMinimum(height: CGFloat, count: Int, meterWidth: CGFloat) -> CGFloat {
        2 * height * horizontalInsetRatio + CGFloat(count) * meterWidth + CGFloat(count - 1) * height * meterGapRatio
    }

    fileprivate static func compactMinimum(count: Int) -> CGFloat {
        16 + 34 * CGFloat(count) + 6 * CGFloat(count - 1)
    }

    fileprivate static func compactMeterLayout(available: CGFloat, count: Int)
        -> (inset: CGFloat, gap: CGFloat, meterWidth: CGFloat, width: CGFloat)? {
        guard count > 0, available >= compactMinimum(count: count) else { return nil }
        let inset: CGFloat = 8
        let cap = max(compactWidthCap, 2 * inset + CGFloat(count) * compactCellWidth + CGFloat(count - 1) * 8)
        let width = min(cap, available)
        let gap = min(8, max(6, (width - compactMinimum(count: count)) / CGFloat(max(1, count - 1)) + 6))
        return (inset, gap, (width - 2 * inset - gap * CGFloat(count - 1)) / CGFloat(count), width)
    }

    fileprivate static func barsWidth(count: Int) -> CGFloat { 13 + 10 * CGFloat(count) }

    static func stage(available: CGFloat, previous: DockStage?, height: CGFloat, readings: [UsageReading])
        -> DockStage {
        let count = max(1, readings.count)
        let widths = meterWidths(height: height, readings: readings)
        return DockStage.fitting(available, previous: previous, requirements: [
            (.normal, normalMinimum(height: height, count: count, meterWidth: widths.readableMinimum)),
            (.compact, compactMinimum(count: count)),
            (.pinchedPlus, barsWidth(count: count) + 45),
            (.pinched, 48), (.micro, 28)
        ])
    }

    // Compact cells are narrow, so every five-hour meter is just "5h"; the weekly
    // meter beside it carries the account name and the color ties the pair together.
    fileprivate static func compactName(for label: String) -> String {
        label.hasSuffix(" 5h") ? "5h" : label
    }

    private let bubbleView = BubbleView()
    private let hoverCard = HoverCardPanel()
    private var location: DockLocation?
    private var stage: DockStage?
    private var readings: [UsageReading] = []
    /// The bubble row and compact view leave out the hover-only rows.
    private var bubbleReadings: [UsageReading] = []
    private var theme: DocksideTheme = .material
    private var openTimer: Timer?
    private var usageDisplayTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var glassSettingsTimer: Timer?
    var onGlassAppearanceRefresh: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = bubbleView
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = theme == .material
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        bubbleView.onHover = { [weak self] inside in self?.bubbleHoverChanged(inside) }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshGlassAppearance() } }
        orderOut(nil)
    }

    func update(_ readings: [UsageReading]) {
        self.readings = readings
        bubbleReadings = readings.filter { !$0.hoverOnly }
        bubbleView.update(bubbleReadings, fable: readings.filter { $0.hoverOnly })
        hoverCard.update(readings)
        if let location {
            let previousFrame = frame
            place(leftOf: location)
            if frame == previousFrame, hoverCard.isVisible { placeHoverCard(at: location) }
        }
        scheduleUsageDisplayRefresh()
    }

    func setTheme(_ theme: DocksideTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        hasShadow = theme == .material
        bubbleView.setTheme(theme)
        hoverCard.setTheme(theme)
        glassSettingsTimer?.invalidate()
        glassSettingsTimer = nil
        if theme.usesGlass {
            // Poll only while a glass theme is selected.
            glassSettingsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshGlassAppearance() }
            }
        }
    }

    func stop() {
        orderOut(nil)
        glassSettingsTimer?.invalidate()
        glassSettingsTimer = nil
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        accessibilityObserver = nil
    }

    func place(leftOf location: DockLocation?) {
        guard let location, location.orientation == .bottom else {
            self.location = nil
            orderOut(nil)
            return
        }
        let screenChanged = self.location.map {
            $0.screenFrame != location.screenFrame || $0.backingScale != location.backingScale
        } ?? false
        self.location = location
        let height = location.frame.height
        let end = location.frame.minX - Self.dockGap
        let available = end - location.screenFrame.minX - 4
        let next = Self.stage(available: available, previous: screenChanged ? nil : stage,
                              height: height, readings: bubbleReadings)
        let count = max(1, bubbleReadings.count)
        let width: CGFloat
        switch next {
        case .normal:
            let widths = Self.meterWidths(height: height, readings: bubbleReadings)
            width = min(available, Self.normalMinimum(height: height, count: count, meterWidth: widths.natural))
        case .compact:
            width = Self.compactMeterLayout(available: available, count: count)?.width ?? available
        case .pinchedPlus:
            width = Self.barsWidth(count: count) + 45
        case .pinched:
            width = max(48, min(Self.barsWidth(count: count), (available / 4).rounded(.down) * 4))
        case .micro: width = 24
        case .pinchedStatsOnly, .hidden: width = 0
        }
        let changedStage = stage != next
        stage = next
        if changedStage { bubbleView.setStage(next) }
        guard width > 0 else { orderOut(nil); return }
        let plate = location.snapped(NSRect(x: end - width, y: location.plateY, width: width, height: height))
        let changedFrame = frame != plate
        if changedFrame { setFrame(plate, display: true) }
        if !isVisible {
            orderFrontRegardless()
            refreshUsageDisplay()
        }
        if hoverCard.isVisible, changedFrame || changedStage || screenChanged { placeHoverCard(at: location) }
    }

    override func orderOut(_ sender: Any?) {
        usageDisplayTimer?.invalidate()
        usageDisplayTimer = nil
        hideHoverCard()
        super.orderOut(sender)
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .rightMouseDown, let contentView else { return super.sendEvent(event) }
        DocksideContextMenu.popUp(with: event, for: contentView)
    }

    override func mouseDown(with event: NSEvent) {}
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func scheduleUsageDisplayRefresh() {
        usageDisplayTimer?.invalidate()
        usageDisplayTimer = nil
        guard isVisible else { return }
        let now = Date()
        let reset = readings.filter { $0.isCurrent(at: now) }.compactMap(\.resetsAt).min()
        guard let reset else { return }
        usageDisplayTimer = Timer.scheduledTimer(withTimeInterval: min(60, reset.timeIntervalSince(now)),
                                                 repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUsageDisplay() }
        }
    }

    private func refreshUsageDisplay() {
        bubbleView.refreshUsageDisplay()
        if hoverCard.isVisible, let location {
            hoverCard.update(readings)
            placeHoverCard(at: location)
        }
        scheduleUsageDisplayRefresh()
    }

    private func bubbleHoverChanged(_ inside: Bool) {
        if inside {
            openTimer?.invalidate()
            guard !hoverCard.isVisible else { return }
            openTimer = Timer.scheduledTimer(withTimeInterval: stage?.hoverDelay ?? 0.3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.showHoverCard() }
            }
        } else {
            hideHoverCard()
        }
    }

    private func showHoverCard() {
        guard isVisible, let location else { return }
        hoverCard.update(readings)
        placeHoverCard(at: location)
        hoverCard.show()
    }

    private func placeHoverCard(at location: DockLocation) {
        let plate = location.hoverFrame(size: hoverCard.size(for: readings), x: frame.minX, above: frame.maxY)
        if hoverCard.frame != plate { hoverCard.setFrame(plate, display: true) }
    }

    private func hideHoverCard() {
        openTimer?.invalidate()
        openTimer = nil
        hoverCard.hide()
    }

    private func refreshGlassAppearance() {
        bubbleView.refreshGlassAppearance()
        hoverCard.refreshGlassAppearance()
        onGlassAppearanceRefresh?()
    }
}

@MainActor
private final class BubbleView: NSView {
    private let meters: UsageMetersView
    private let backdrop: GlassBackdropView
    var onHover: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        let meters = UsageMetersView(frame: .zero)
        self.meters = meters
        backdrop = GlassBackdropView(contentView: meters, cornerRadius: BubblePanel.dockPlateCornerRadius)
        super.init(frame: frameRect)
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)
        setAccessibilityElement(true)
        setAccessibilityLabel("AI usage")
        addTrackingArea(NSTrackingArea(rect: .zero,
                                      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    func update(_ readings: [UsageReading], fable: [UsageReading]) {
        meters.readings = readings
        meters.fableReadings = fable
        refreshUsageDisplay()
    }

    func refreshUsageDisplay() {
        let now = Date()
        setAccessibilityValue((meters.readings + meters.fableReadings).map { reading in
            let used = reading.isCurrent(at: now) ? reading.percentageText(at: now) + " used" : "unavailable"
            let detail = [reading.resetLine(at: now).map { "resets in \($0)" }, reading.verdictLine(at: now)]
                .compactMap { $0 }
            return ([reading.label + " " + used] + detail).joined(separator: ", ")
        }.joined(separator: ". "))
        meters.needsDisplay = true
    }

    func setStage(_ stage: DockStage) {
        meters.stage = stage
        meters.needsDisplay = true
    }

    func setTheme(_ theme: DocksideTheme) {
        meters.theme = theme
        backdrop.setTheme(theme)
        meters.needsDisplay = true
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        meters.needsDisplay = true
    }
}

@MainActor
private final class UsageMetersView: NSView {
    var readings: [UsageReading] = []
    /// Hover-only Fable readings; each one draws a sub-bar under its account's weekly meter.
    var fableReadings: [UsageReading] = []
    var theme: DocksideTheme = .material
    var stage: DockStage = .normal
    private var cachedFonts: (height: CGFloat, width: CGFloat, labels: [String], fonts: BubblePanel.MeterFonts)?
    /// Fixed clock for the countdown text; nil reads the current time at each draw.
    var now: Date?
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        switch stage {
        case .normal: break
        case .compact: drawCompactMeters(); return
        case .pinchedPlus, .pinched, .micro: drawPinchedMeters(); return
        case .hidden, .pinchedStatsOnly: return
        }
        let height = bounds.height
        let count = readings.count
        let now = self.now ?? Date()
        let widths = BubblePanel.meterWidths(height: height, readings: readings)
        guard let layout = BubblePanel.meterLayout(
            height: height, available: bounds.width, count: count,
            naturalMeterWidth: widths.natural, minimumMeterWidth: widths.minimum) else {
            return
        }
        let inset = layout.inset
        let gap = layout.gap
        let meterWidth = layout.meterWidth
        let labels = readings.map(\.label)
        let fonts: BubblePanel.MeterFonts
        if let cachedFonts, cachedFonts.height == height, cachedFonts.width == meterWidth, cachedFonts.labels == labels {
            fonts = cachedFonts.fonts
        } else {
            fonts = BubblePanel.fittedMeterFonts(height: height, readings: readings, meterWidth: meterWidth)
            cachedFonts = (height, meterWidth, labels, fonts)
        }
        let barGap = height * 0.06
        let barHeight = theme == .material ? 3 : height * 0.08
        let resetFont = NSFont.systemFont(ofSize: max(6, height * 9 / 58))
        let resetHeight = fontHeight(resetFont)
        let resetGap = theme == .material ? 7 : height * 4 / 58
        let blockHeight = resetHeight + resetGap + barHeight + barGap + fonts.lineHeight
        let resetY = (height - blockHeight) / 2
        let barY = resetY + resetHeight + resetGap
        let lineY = barY + barHeight + barGap

        let palette = docksidePalette
        for (index, reading) in readings.enumerated() {
            let x = inset + CGFloat(index) * (meterWidth + gap)
            drawMeterTitleLine(reading, at: now,
                               in: NSRect(x: x, y: lineY, width: meterWidth, height: fonts.lineHeight),
                               fonts: fonts, showReset: false,
                               palette: palette, theme: theme)
            let barRect = NSRect(x: x, y: barY, width: meterWidth, height: barHeight)
            if let fable = BubblePanel.fableReading(for: reading, in: fableReadings) {
                let strip = theme == .material
                    ? NSRect(x: x, y: barRect.midY - 5.5, width: meterWidth, height: 1.5)
                    : BubblePanel.fableSubBarRect(under: barRect, dockHeight: height)
                drawMeter(fable, in: strip, at: now, dockHeight: height, palette: palette, theme: theme,
                          segmentBasis: barHeight, showsPace: false)
            }
            drawMeter(reading, in: barRect, at: now, dockHeight: height, palette: palette, theme: theme)
            if let reset = reading.resetLine(at: now) {
                drawText(reset, in: NSRect(x: x, y: resetY, width: meterWidth, height: resetHeight),
                         font: resetFont, color: palette.tertiary)
            }
            if theme == .material, index + 1 < count {
                palette.border.setFill()
                NSRect(x: x + meterWidth + gap / 2 - 0.25, y: 10, width: 0.5, height: max(0, height - 20)).fill()
            }
        }
    }

    private func drawCompactMeters() {
        let now = self.now ?? Date()
        let count = readings.count
        guard let layout = BubblePanel.compactMeterLayout(
            available: bounds.width, count: count) else { return }
        let height = bounds.height
        let verticalInset = min(4, height * 0.07)
        let nameFont = NSFont.systemFont(ofSize: min(10, max(7.5, layout.meterWidth * 0.24)),
                                         weight: .medium)
        let percentFont = NSFont.monospacedDigitSystemFont(
            ofSize: min(11, max(8, layout.meterWidth * 0.27)), weight: .semibold)
        let nameHeight = fontHeight(nameFont)
        let percentHeight = fontHeight(percentFont)
        let labelGap = max(1, height * 0.018)
        let nameY = height - verticalInset - nameHeight
        let percentY = nameY - labelGap - percentHeight
        let meterGap = max(1, height * 0.02)
        let barHeight = max(0, percentY - meterGap - verticalInset)
        guard barHeight > 0 else { return }
        let palette = docksidePalette
        let segmentCount = 8
        let segmentGap = min(1.3, max(0.65, height * 0.018))
        let segmentHeight = (barHeight - segmentGap * CGFloat(segmentCount - 1)) / CGFloat(segmentCount)
        guard theme == .material || segmentHeight > 0 else { return }

        for index in 0..<max(0, count - 1) {
            let x = layout.inset + CGFloat(index + 1) * layout.meterWidth
                + CGFloat(index) * layout.gap + layout.gap / 2
            let separator = NSBezierPath()
            separator.lineWidth = theme == .material ? 0.5 : 0.75
            separator.move(to: NSPoint(x: x, y: verticalInset))
            separator.line(to: NSPoint(x: x, y: height - verticalInset))
            palette.border.setStroke()
            separator.stroke()
        }

        for (index, reading) in readings.enumerated() {
            let cellX = layout.inset + CGFloat(index) * (layout.meterWidth + layout.gap)
            let cell = NSRect(x: cellX, y: 0, width: layout.meterWidth, height: height)
            let shortName = reading.isWeekly ? reading.label : BubblePanel.compactName(for: reading.label)
            let name = theme == .material ? shortName.uppercased() : shortName
            drawText(name,
                     in: NSRect(x: cell.minX, y: nameY, width: cell.width, height: nameHeight),
                     font: nameFont, color: palette.secondary, alignment: .center)
            let percentage = reading.percentageText(at: now)
            let percentageColor = theme == .material ? palette.primary : palette.provider(reading.provider)
            drawText(percentage,
                     in: NSRect(x: cell.minX, y: percentY, width: cell.width, height: percentHeight),
                     font: percentFont, color: percentageColor, alignment: .center)

            if theme == .material {
                drawVertical(reading, x: cell.midX, y: verticalInset, height: barHeight, width: 3, now: now)
                continue
            }
            let barWidth = min(13, max(10, layout.meterWidth * 0.32))
            let bar = NSRect(x: cell.midX - barWidth / 2, y: verticalInset,
                             width: barWidth, height: barHeight)
            let share = reading.share(at: now) ?? 0
            let filledColor = palette.provider(reading.provider)
            for segmentIndex in 0..<segmentCount {
                let segment = NSRect(x: bar.minX,
                                     y: bar.minY + CGFloat(segmentIndex) * (segmentHeight + segmentGap),
                                     width: bar.width, height: segmentHeight)
                let color = CGFloat(segmentIndex) < share * CGFloat(segmentCount)
                    ? filledColor : palette.track
                color.setFill()
                if theme == .pixel || theme == .ticks {
                    segment.fill()
                } else {
                    NSBezierPath(roundedRect: segment, xRadius: min(1.5, segmentHeight / 2),
                                 yRadius: min(1.5, segmentHeight / 2)).fill()
                }
            }

            if let pace = reading.pace(at: now) {
                let tickHeight = min(2, max(1, segmentHeight * 0.7))
                let y = min(bar.maxY - tickHeight, max(bar.minY, bar.minY + bar.height * pace - tickHeight / 2))
                let tick = NSRect(x: bar.minX, y: y, width: bar.width, height: tickHeight)
                palette.primary.setFill()
                tick.fill()
            }
        }
    }

    private func drawPinchedMeters() {
        guard !readings.isEmpty else { return }
        let now = self.now ?? Date()
        let palette = docksidePalette
        if stage == .micro {
            let step = min(7, max(0, (bounds.height - 10) / CGFloat(readings.count)))
            for (index, reading) in readings.enumerated() {
                let center = bounds.midY + (CGFloat(readings.count - 1) / 2 - CGFloat(index)) * step
                let rect = NSRect(x: bounds.midX - 6, y: center - 1, width: 12, height: min(2, step))
                drawMeter(reading, in: rect, at: now, dockHeight: bounds.height,
                          palette: palette, theme: .material, showsPace: false)
                if let pace = reading.pace(at: now) {
                    palette.primary.setFill()
                    NSRect(x: rect.minX + rect.width * pace - 0.25, y: center - 1.5, width: 0.5, height: 3).fill()
                }
            }
            return
        }

        var start: CGFloat = 5
        if stage == .pinchedPlus {
            let hero = readings.max { ($0.share(at: now) ?? -1) < ($1.share(at: now) ?? -1) }!
            let cell = NSRect(x: 5, y: bounds.midY, width: 38, height: 17)
            drawText(hero.percentageText(at: now), in: cell, font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold),
                     color: palette.provider(hero.provider), alignment: .center)
            drawText(heroTag(hero), in: NSRect(x: 5, y: bounds.midY - 12, width: 38, height: 11),
                     font: .systemFont(ofSize: 8, weight: .medium), color: palette.secondary, alignment: .center)
            palette.border.setFill()
            NSRect(x: 45, y: 10, width: 0.5, height: max(0, bounds.height - 20)).fill()
            start = 48
        }
        let step = max(0, (bounds.width - start - 5) / CGFloat(readings.count))
        for (index, reading) in readings.enumerated() {
            let isShort = reading.duration == 5 * 3600
            let width = min(max(0, step - 1), isShort ? 2 : 4)
            drawVertical(reading, x: start + (CGFloat(index) + 0.5) * step,
                         y: 9, height: max(0, bounds.height - 18), width: width,
                         now: now, overhang: min(9, step - 0.5))
        }
    }

    private func drawVertical(_ reading: UsageReading, x: CGFloat, y: CGFloat, height: CGFloat,
                              width: CGFloat, now: Date, overhang: CGFloat = 9) {
        let palette = docksidePalette
        let share = reading.share(at: now) ?? 0
        palette.track.setFill()
        NSRect(x: x - 0.5, y: y, width: 1, height: height).fill()
        let color = palette.provider(reading.provider)
        color.setFill()
        NSRect(x: x - width / 2, y: y, width: width, height: height * share).fill()
        if share >= 0.9, stage == .pinched || stage == .pinchedPlus {
            NSRect(x: x - width / 2, y: y + height + 2, width: width, height: 1).fill()
        }
        if let pace = reading.pace(at: now), overhang > 0 {
            palette.primary.setFill()
            NSRect(x: x - overhang / 2, y: y + height * pace - 0.5, width: overhang, height: 1).fill()
        }
    }

    private func heroTag(_ reading: UsageReading) -> String {
        let window = reading.duration == 5 * 3600 ? "5H" : "WK"
        switch reading.provider {
        case .claude: return "CL " + window
        case .codex: return "CDX"
        case .gemini: return "GEM"
        case .feed:
            let prefix = String(reading.label.prefix(2)).uppercased()
            return reading.duration == nil ? prefix : prefix + " " + window
        }
    }
}

@MainActor
private final class HoverCardPanel: NSPanel {
    private static let width: CGFloat = 260
    fileprivate static let rowHeight: CGFloat = 48
    private let cardView: HoverCardView

    init() {
        let cardView = HoverCardView()
        self.cardView = cardView
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 1),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = cardView
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        orderOut(nil)
    }

    func size(for readings: [UsageReading]) -> NSSize {
        let fonts = BubblePanel.meterFonts(nameSize: 12, percentSize: 13)
        let now = Date()
        let naturalWidth = readings.map {
            BubblePanel.meterTitleLineWidth($0, at: now, fonts: fonts)
        }.max() ?? 0
        return NSSize(width: max(Self.width, ceil(naturalWidth) + 36),
                      height: 24 + Self.rowHeight * CGFloat(max(1, readings.count)))
    }

    func update(_ readings: [UsageReading]) { cardView.update(readings) }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        cardView.setTheme(theme)
    }

    func refreshGlassAppearance() { cardView.refreshGlassAppearance() }

    func show() {
        orderFrontRegardless()
    }

    func hide() {
        orderOut(nil)
    }
}

@MainActor
private final class HoverCardView: NSView {
    private let rows: HoverCardRowsView
    private let backdrop: GlassBackdropView

    override init(frame frameRect: NSRect) {
        let rows = HoverCardRowsView(frame: .zero)
        self.rows = rows
        backdrop = GlassBackdropView(contentView: rows, cornerRadius: 14)
        super.init(frame: frameRect)
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
    }

    func update(_ readings: [UsageReading]) {
        rows.readings = readings
        rows.needsDisplay = true
    }

    func setTheme(_ theme: DocksideTheme) {
        rows.theme = theme
        backdrop.setTheme(theme)
        rows.needsDisplay = true
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rows.needsDisplay = true
    }
}

@MainActor
private final class HoverCardRowsView: NSView {
    var readings: [UsageReading] = []
    var theme: DocksideTheme = .material
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let padding: CGFloat = 12
        let rowHeight = HoverCardPanel.rowHeight
        let fonts = BubblePanel.meterFonts(nameSize: 12, percentSize: 13)
        let barGap: CGFloat = 3.5
        let barHeight: CGFloat = 4.5
        let palette = docksidePalette
        let now = Date()

        for (index, reading) in readings.enumerated() {
            let top = bounds.maxY - padding - CGFloat(index) * rowHeight
            let lineY = top - fonts.lineHeight
            meterFillColor(for: reading, palette: palette).setFill()
            NSBezierPath(roundedRect: NSRect(x: padding, y: lineY + 4, width: 6, height: 6),
                         xRadius: 1.5, yRadius: 1.5).fill()
            drawMeterTitleLine(reading, at: now,
                               in: NSRect(x: padding + 12, y: lineY, width: bounds.width - padding * 2 - 12,
                                          height: fonts.lineHeight),
                               fonts: fonts, showReset: true, palette: palette, theme: theme)
            drawMeter(reading,
                      in: NSRect(x: padding, y: lineY - barGap - barHeight,
                                 width: bounds.width - padding * 2, height: barHeight),
                      at: now, dockHeight: 58, palette: palette, theme: theme)
            if let verdict = reading.verdictLine(at: now) {
                drawText(verdict,
                         in: NSRect(x: padding, y: top - rowHeight + 3,
                                    width: bounds.width - padding * 2, height: 14),
                         font: NSFont.systemFont(ofSize: 11), color: palette.secondary)
            }
            if index + 1 < readings.count {
                let divider = NSBezierPath()
                divider.lineWidth = 0.5
                divider.move(to: NSPoint(x: padding, y: top - rowHeight))
                divider.line(to: NSPoint(x: bounds.maxX - padding, y: top - rowHeight))
                palette.border.setStroke()
                divider.stroke()
            }
        }
    }
}

@MainActor
final class GlassBackdropView: NSView {
    private let content: NSView
    private var glassView: NSView?
    private let glassContent = NSView()
    private let legacyView = NSVisualEffectView(frame: .zero)
    private let opaqueView: OpaqueBackdropView
    private let cornerRadius: CGFloat
    private var theme = DocksideTheme.material
    private var glassSettings: (tinted: Bool, dark: Bool, reduced: Bool)?

    init(contentView: NSView, cornerRadius: CGFloat) {
        content = contentView
        self.cornerRadius = cornerRadius
        opaqueView = OpaqueBackdropView(cornerRadius: cornerRadius)
        super.init(frame: .zero)
        glassContent.wantsLayer = true
        glassContent.layer?.masksToBounds = true
        legacyView.material = .hudWindow
        legacyView.blendingMode = .behindWindow
        legacyView.state = .active
        legacyView.wantsLayer = true
        legacyView.layer?.masksToBounds = true
        addSubview(opaqueView)
        addSubview(content)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        glassView?.frame = bounds
        glassContent.frame = bounds
        legacyView.frame = bounds
        opaqueView.frame = bounds
        content.frame = bounds
        if theme.usesGlass {
            let radius = min(cornerRadius, max(8, (bounds.height * 0.26).rounded()))
            if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
                glass.cornerRadius = radius
            }
            glassContent.layer?.cornerRadius = radius
            legacyView.layer?.cornerRadius = radius
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
        opaqueView.needsDisplay = true
        content.needsDisplay = true
    }

    func setTheme(_ theme: DocksideTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        opaqueView.theme = theme
        opaqueView.needsDisplay = true
        glassSettings = nil
        if !theme.usesGlass {
            glassView?.removeFromSuperview()
            glassView = nil
            legacyView.removeFromSuperview()
            opaqueView.isHidden = false
        }
        refreshAppearance()
    }

    func refreshAppearance() {
        guard theme.usesGlass else { return }
        let tinted = UserDefaults.standard.bool(forKey: "NSGlassDiffusionSetting")
        let dark = docksidePalette.dark
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if let settings = glassSettings, settings.tinted == tinted, settings.dark == dark, settings.reduced == reduced {
            return
        }
        glassSettings = (tinted, dark, reduced)
        opaqueView.isHidden = !reduced
        if #available(macOS 26.0, *) {
            if glassView == nil, !reduced {
                let glass = NSGlassEffectView(frame: bounds)
                glass.contentView = glassContent
                glassView = glass
                addSubview(glass, positioned: .below, relativeTo: content)
            }
            if let glass = glassView as? NSGlassEffectView {
                glass.isHidden = reduced
                glass.style = tinted ? .regular : .clear
                glass.tintColor = tinted ? (dark ? NSColor.black : .white).withAlphaComponent(BubblePanel.tintAlpha) : nil
                glassContent.layer?.backgroundColor = !tinted || !dark ? nil
                    : NSColor.black.withAlphaComponent(BubblePanel.darkGlassVeilAlpha).cgColor
                glassContent.layer?.borderWidth = tinted ? 1 : 0
                glassContent.layer?.borderColor = NSColor.white.withAlphaComponent(BubblePanel.glassRimAlpha).cgColor
            }
        } else {
            if legacyView.superview == nil { addSubview(legacyView, positioned: .below, relativeTo: content) }
            legacyView.isHidden = reduced
        }
        needsLayout = true
    }
}

@MainActor
private final class OpaqueBackdropView: NSView {
    private let cornerRadius: CGFloat
    var theme = DocksideTheme.material

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let palette = docksidePalette
        guard theme == .material else {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return
        }
        let radius = DocksidePalette.cornerRadius(height: bounds.height)
        let plate = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
        palette.plate.setFill()
        plate.fill()
        palette.border.setStroke()
        plate.lineWidth = 0.5
        plate.stroke()
    }
}

@MainActor
private func drawMeterTitleLine(_ reading: UsageReading, at now: Date, in rect: NSRect,
                                fonts: BubblePanel.MeterFonts,
                                showReset: Bool,
                                palette: DocksidePalette, theme: DocksideTheme) {
    let percent = reading.percentageText(at: now)
    let nearLimit = (reading.share(at: now) ?? 0) >= 0.9
    let percentFont = theme == .material && !nearLimit
        ? NSFont.monospacedDigitSystemFont(ofSize: fonts.percent.pointSize, weight: .medium) : fonts.percent
    let percentWidth = ceil(textSize(percent, font: percentFont).width)
    let nameWidth = min(ceil(textSize(reading.label, font: fonts.name).width),
                        max(0, rect.width - percentWidth - fonts.gap))
    let gap = fonts.gap
    let baselineOffset = fonts.percent.ascender - fonts.name.ascender
    let percentX = rect.maxX - percentWidth
    let nameColor = palette.secondary
    drawText(reading.label,
             in: NSRect(x: rect.minX, y: rect.minY - baselineOffset,
                        width: nameWidth, height: rect.height),
             font: fonts.name, color: nameColor)
    drawText(percent,
             in: NSRect(x: percentX, y: rect.minY, width: percentWidth, height: rect.height),
             font: percentFont, color: palette.primary, alignment: .right)
    if theme == .material, nearLimit {
        meterFillColor(for: reading, palette: palette).setFill()
        NSRect(x: percentX, y: rect.minY - 0.5, width: percentWidth, height: 1).fill()
    }

    if showReset, let reset = reading.resetLine(at: now) {
        let resetX = rect.minX + nameWidth + gap
        let resetWidth = percentX - resetX - gap
        if resetWidth >= textSize(reset, font: fonts.name).width {
            drawText(reset,
                     in: NSRect(x: resetX, y: rect.minY - baselineOffset,
                                width: resetWidth, height: rect.height),
                     font: fonts.name, color: palette.tertiary)
        }
    }
}

@MainActor
private func drawMeter(_ reading: UsageReading, in rect: NSRect, at now: Date,
                       dockHeight: CGFloat, palette: DocksidePalette, theme: DocksideTheme,
                       segmentBasis: CGFloat? = nil, showsPace: Bool = true) {
    guard rect.width > 0, rect.height > 0 else { return }
    let share = reading.share(at: now)
    let filledColor = meterFillColor(for: reading, palette: palette)
    if theme == .material {
        let trackHeight = showsPace ? 1 : 0.75
        palette.track.setFill()
        NSRect(x: rect.minX, y: rect.midY - trackHeight / 2, width: rect.width, height: trackHeight).fill()
        filledColor.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: rect.width * (share ?? 0), height: rect.height).fill()
    } else if theme == .pixel || theme == .ticks {
        let gap = max(0.7, rect.height * 0.24)
        let count = max(1, Int(rect.width / ((segmentBasis ?? rect.height) * 1.65)))
        let segmentWidth = max(0, (rect.width - gap * CGFloat(count - 1)) / CGFloat(count))
        let filledSegments: CGFloat = CGFloat(min(1, max(0, share ?? 0))) * CGFloat(count)
        for index in 0..<count {
            let segment = NSRect(x: rect.minX + CGFloat(index) * (segmentWidth + gap), y: rect.minY,
                                 width: segmentWidth, height: rect.height)
            (CGFloat(index) < filledSegments
             ? filledColor : palette.track).setFill()
            segment.fill()
        }
    } else {
        let track = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        palette.track.setFill()
        track.fill()
        if let share, share > 0 {
            let fill = NSRect(x: rect.minX, y: rect.minY, width: rect.width * share, height: rect.height)
            NSGraphicsContext.saveGraphicsState()
            track.addClip()
            filledColor.setFill()
            fill.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
    if showsPace, let pace = reading.pace(at: now) {
        let tickWidth = theme == .material ? 1 : max(1.5, dockHeight * 2 / 58)
        let tickExtension = theme == .material ? (9 - rect.height) / 2 : dockHeight * 3 / 58
        let tick = NSRect(x: rect.minX + rect.width * pace - tickWidth / 2,
                          y: rect.minY - tickExtension,
                          width: tickWidth, height: rect.height + 2 * tickExtension)
        palette.primary.setFill()
        tick.fill()
    }
}

func meterFillColor(for reading: UsageReading, palette: DocksidePalette) -> NSColor {
    reading.hoverOnly ? palette.fable : palette.provider(reading.provider)
}
