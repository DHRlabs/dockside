import AppKit

@MainActor
final class BubblePanel: NSPanel {
    static let dockGap: CGFloat = 8
    // Picked to match the corner curvature of the 58-point Tahoe Dock plate.
    static let dockPlateCornerRadius: CGFloat = 15
    fileprivate static let compactWidthCap: CGFloat = 216
    fileprivate static let compactCellWidth: CGFloat = 46
    fileprivate static let compactSparkGap: CGFloat = 8
    fileprivate static let compactSparkWidth = compactCellWidth + compactSparkGap
    fileprivate static let pinchedSparkWidth: CGFloat = 12
    // Dark-mode Dock plate calibration: black tint over regular glass.
    static let tintAlpha: CGFloat = 0.55
    // Measured black veil compensating for NSGlassEffectView's brighter black tint.
    static let darkGlassVeilAlpha: CGFloat = 0.70
    // A one-point inner rim, tuned against the Dock's lighter plate edge.
    static let glassRimAlpha: CGFloat = 0.22

    /// One account's readings: its five-hour window above its weekly (or only) window.
    struct UsageGroup {
        let name: String
        let provider: UsageReading.Provider
        var fiveHour: UsageReading?
        var weekly: UsageReading?
        var fable: UsageReading?

        /// The reading that stands for the account when only one fits.
        var lead: UsageReading? { weekly ?? fiveHour }
        var readings: [UsageReading] { [fiveHour, weekly, fable].compactMap { $0 } }

        func markerColor(_ palette: DocksidePalette) -> NSColor {
            iconTint(palette) ?? palette.provider(barProvider)
        }

        var icon: AccountIcon? {
            switch provider {
            case .claude: return .claude
            case .codex: return .codex
            case .gemini: return .antigravity
            case .grok, .deepseek, .openrouter: return nil
            case .feed: return lead?.isAnthropicFeedAccount == true ? .claude : nil
            }
        }

        /// The provider whose service color fills the account's bars; every Anthropic seat uses Claude's.
        var barProvider: UsageReading.Provider { lead?.barProvider ?? provider }

        /// A seat keeps its own color on the Claude icon; the main Claude account keeps the icon's own orange.
        func iconTint(_ palette: DocksidePalette) -> NSColor? {
            guard case .feed(let hex) = provider, icon == .claude, feedColor(hex) != nil else { return nil }
            return palette.provider(provider)
        }
    }

    enum AccountIcon: String, CaseIterable {
        case claude, codex, antigravity, spark

        static let height: CGFloat = 13
        static let topInset: CGFloat = 4

        static let images: [Self: NSImage] = Dictionary(uniqueKeysWithValues: allCases.compactMap { icon in
            let fileExtension = icon == .claude ? "svg" : "png"
            #if SWIFT_PACKAGE
            let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
            #else
            let bundle = Bundle.main
            #endif
            let url = bundle.url(forResource: icon.rawValue, withExtension: fileExtension, subdirectory: "AccountIcons")
            return url.flatMap { NSImage(contentsOf: $0) }.map { (icon, $0) }
        })
    }

    fileprivate static func baseName(_ reading: UsageReading) -> String {
        if reading.hoverOnly, reading.label.hasSuffix(" Fable") { return String(reading.label.dropLast(6)) }
        if reading.isFiveHour, reading.label.hasSuffix(" 5h") { return String(reading.label.dropLast(3)) }
        return reading.label
    }

    /// Groups the windows by account in first-appearance order.
    static func groups(_ readings: [UsageReading]) -> [UsageGroup] {
        var order: [String] = []
        var byKey: [String: UsageGroup] = [:]
        for reading in readings {
            let name = baseName(reading)
            let key = reading.account ?? name
            var group = byKey[key] ?? {
                order.append(key)
                return UsageGroup(name: name, provider: reading.provider)
            }()
            if reading.hoverOnly {
                if group.fable == nil { group.fable = reading }
            } else if reading.isFiveHour {
                if group.fiveHour == nil { group.fiveHour = reading }
            } else if group.weekly == nil {
                group.weekly = reading
            }
            byKey[key] = group
        }
        return order.compactMap { byKey[$0] }
    }

    /// Scale against the 50-point Dock the geometry is specified at.
    fileprivate static func scale(_ height: CGFloat) -> CGFloat { min(1.25, max(0.9, height / 50)) }

    /// Linear through the (height, value) anchors, extending the nearest segment.
    private static func interpolate(_ height: CGFloat, _ anchors: [(CGFloat, CGFloat)]) -> CGFloat {
        let index = height <= anchors[1].0 ? 0 : 1
        let (h0, v0) = anchors[index], (h1, v1) = anchors[index + 1]
        return v0 + (v1 - v0) * (height - h0) / (h1 - h0)
    }

    static func normalLayout(height: CGFloat, count: Int)
        -> (inset: CGFloat, gap: CGFloat, columnWidth: CGFloat, width: CGFloat) {
        let column = max(52, min(78, interpolate(height, [(48, 68), (50, 69), (58, 76)]).rounded()))
        let inset = max(8, min(15, (height * 0.25).rounded()))
        let gap = max(6, min(10, (height * 0.18).rounded()))
        let width = 2 * inset + CGFloat(count) * column + CGFloat(max(0, count - 1)) * gap
        return (inset, gap, column, width)
    }

    fileprivate static func normalMinimum(height: CGFloat, count: Int) -> CGFloat {
        normalLayout(height: height, count: count).width
    }

    fileprivate static func compactMinimum(count: Int) -> CGFloat {
        16 + 40 * CGFloat(count) + 6 * CGFloat(max(0, count - 1))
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

    /// Compact stacks under each account: the footprint every cell shares, and how a pair splits it.
    /// A single window fills the whole span. Pace ticks reach one point past each stack edge.
    fileprivate static func compactStackLayout(meterWidth: CGFloat)
        -> (span: CGFloat, gap: CGFloat, fiveHour: CGFloat, weekly: CGFloat) {
        let span = min(36, (meterWidth * 0.7).rounded())
        let gap: CGFloat = 4
        let fiveHour = max(6, ((span - gap) * 0.25).rounded())
        return (span, gap, fiveHour, span - gap - fiveHour)
    }

    fileprivate static func barsWidth(count: Int) -> CGFloat { 10 + 12 * CGFloat(count) }

    static func stage(available: CGFloat, previous: DockStage?, height: CGFloat, readings: [UsageReading],
                      hasSpark: Bool = false)
        -> DockStage {
        let accounts = groups(readings).count
        let count = max(1, accounts)
        let appendsSpark = hasSpark && accounts > 0
        let pinchedExtra = appendsSpark ? pinchedSparkWidth : 0
        return DockStage.fitting(available, previous: previous, requirements: [
            (.normal, normalMinimum(height: height, count: max(1, accounts + (hasSpark ? 1 : 0)))),
            (.compact, compactMinimum(count: count) + (appendsSpark ? compactSparkWidth : 0)),
            (.pinchedPlus, barsWidth(count: count) + 45 + pinchedExtra),
            (.pinched, 48 + pinchedExtra), (.micro, 28)
        ])
    }

    static func placement(at location: DockLocation, previous: DockStage?, readings: [UsageReading],
                          hasSpark: Bool = false, alignment: DockAlignment = .beside)
        -> (stage: DockStage, frame: NSRect) {
        let height = location.snapped(location.frame.height)
        let end = location.snapped(location.frame.minX - dockGap)
        let available = end - location.snapped(location.screenFrame.minX + 4)
        let next = stage(available: available, previous: previous, height: height, readings: readings, hasSpark: hasSpark)
        let accounts = groups(readings).count
        let count = max(1, accounts)
        let appendsSpark = hasSpark && accounts > 0
        let pinchedExtra = appendsSpark ? pinchedSparkWidth : 0
        let width: CGFloat
        switch next {
        case .normal:
            width = normalMinimum(height: height, count: max(1, accounts + (hasSpark ? 1 : 0)))
        case .compact:
            let extra = appendsSpark ? compactSparkWidth : 0
            if hasSpark && accounts == 0 {
                width = min(available, 16 + compactCellWidth)
            } else {
                width = (compactMeterLayout(available: available - extra, count: count)?.width ?? available - extra) + extra
            }
        case .pinchedPlus:
            width = barsWidth(count: count) + 45 + pinchedExtra
        case .pinched:
            width = max(48 + pinchedExtra, min(barsWidth(count: count) + pinchedExtra, (available / 4).rounded(.down) * 4))
        case .micro: width = 24
        case .pinchedStatsOnly, .hidden: width = 0
        }
        let snappedWidth = location.snapped(width)
        let free = max(0, available - snappedWidth)
        let x = location.snapped(end - snappedWidth - (alignment == .centered ? free / 2 : 0))
        return (next, NSRect(x: x, y: location.snapped(location.plateY),
                             width: snappedWidth, height: height))
    }

    private let bubbleView = BubbleView()
    private let hoverCard = HoverCardPanel()
    private var alignment = DockAlignment.beside
    private var sparkHistory = MinuteSamples<Double?>(capacity: 65)
    private var closeTimer: Timer?
    private var location: DockLocation?
    private var stage: DockStage?
    private var readings: [UsageReading] = []
    /// The bubble row and compact view leave out the hover-only rows.
    private var bubbleReadings: [UsageReading] = []
    private var spark: SparkStatus?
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
        hoverCard.onHover = { [weak self] in self?.hoverCardChanged($0) }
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
        updateContents()
    }

    func updateSpark(_ status: SparkStatus?) {
        if let status {
            let now = Date()
            let sampleTime = status.tpsAt ?? status.checkedAt ?? now
            if status.reachable, let speed = status.tps, speed.isFinite, speed >= 0,
               sampleTime <= now, now.timeIntervalSince(sampleTime) <= 60 {
                sparkHistory.append(speed, at: sampleTime, replacingLast: false)
            } else if !status.reachable || status.tps == nil {
                sparkHistory.append(nil, at: now)
            }
        } else {
            sparkHistory.removeAll()
        }
        spark = status
        updateContents()
    }

    func setAlignment(_ alignment: DockAlignment) {
        guard self.alignment != alignment else { return }
        self.alignment = alignment
        if let location { place(leftOf: location) }
    }

    private func updateContents() {
        bubbleView.update(bubbleReadings, spark: spark)
        hoverCard.update(readings, spark: spark, sparkSamples: sparkHistory.samples(at: Date()))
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
        let (next, plate) = Self.placement(at: location, previous: screenChanged ? nil : stage,
                                          readings: bubbleReadings, hasSpark: spark != nil, alignment: alignment)
        let changedStage = stage != next
        stage = next
        if changedStage { bubbleView.setStage(next) }
        guard plate.width > 0 else { orderOut(nil); return }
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
        let windowRefresh = readings.filter { $0.isCurrent(at: now) }.compactMap(\.resetsAt).min()
            .map { min(60, $0.timeIntervalSince(now)) }
        let bankedExpiry = readings.lazy.flatMap { $0.bankedResets ?? [] }.map(\.expiresAt)
            .filter { $0 > now }.min()?.timeIntervalSince(now)
        guard let interval = [windowRefresh, bankedExpiry].compactMap({ $0 }).min() else { return }
        usageDisplayTimer = Timer.scheduledTimer(withTimeInterval: interval,
                                                 repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUsageDisplay() }
        }
    }

    private func refreshUsageDisplay() {
        bubbleView.refreshUsageDisplay()
        if hoverCard.isVisible, let location {
            hoverCard.update(readings, spark: spark, sparkSamples: sparkHistory.samples(at: Date()))
            placeHoverCard(at: location)
        }
        scheduleUsageDisplayRefresh()
    }

    private func bubbleHoverChanged(_ inside: Bool) {
        if inside {
            closeTimer?.invalidate()
            openTimer?.invalidate()
            guard !hoverCard.isVisible else { return }
            openTimer = Timer.scheduledTimer(withTimeInterval: stage?.hoverDelay ?? 0.3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.showHoverCard() }
            }
        } else {
            openTimer?.invalidate()
            hoverCardChanged(false)
        }
    }

    private func hoverCardChanged(_ inside: Bool) {
        closeTimer?.invalidate()
        guard !inside, hoverCard.isVisible else { return }
        closeTimer = Timer.scheduledTimer(withTimeInterval: 0.24, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideHoverCard() }
        }
    }

    private func showHoverCard() {
        guard isVisible, let location else { return }
        hoverCard.update(readings, spark: spark, sparkSamples: sparkHistory.samples(at: Date()))
        placeHoverCard(at: location)
        hoverCard.show()
    }

    private func placeHoverCard(at location: DockLocation) {
        let size = hoverCard.size(maxWidth: location.screenFrame.width, maxHeight: location.hoverMaxHeight(above: frame.maxY))
        let plate = location.hoverFrame(size: size, x: frame.minX, above: frame.maxY)
        if hoverCard.frame != plate { hoverCard.setFrame(plate, display: true) }
    }

    private func hideHoverCard() {
        closeTimer?.invalidate()
        closeTimer = nil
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

    func update(_ readings: [UsageReading], spark: SparkStatus? = nil) {
        meters.readings = readings
        meters.spark = spark
        refreshUsageDisplay()
    }

    func refreshUsageDisplay() {
        let now = Date()
        let usage = meters.readings.map { reading in
            let used = reading.isCurrent(at: now) ? reading.percentageText(at: now) + " used" : "unavailable"
            let detail = [reading.resetLine(at: now).map { "resets in \($0)" }, reading.verdictLine(at: now)]
                .compactMap { $0 }
            return ([reading.label + " " + used] + detail).joined(separator: ", ")
        }
        let banked = BubblePanel.groups(meters.readings).compactMap { group -> String? in
            guard let resets = group.lead?.availableResets(at: now), !resets.isEmpty else { return nil }
            let count = resets.count
            let noun = count == 1 ? "reset" : "resets"
            let dates = resets.map(\.expiryDateText).formatted(.list(type: .and))
            return "\(group.name): \(count) banked \(noun), expiring \(dates)"
        }
        let spark = meters.spark.map { SparkDrawing.accessibilityText($0, at: now) }
        setAccessibilityValue((usage + banked + [spark].compactMap { $0 }).joined(separator: ". "))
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
final class UsageMetersView: NSView {
    var readings: [UsageReading] = []
    var spark: SparkStatus?
    var theme: DocksideTheme = .material
    var stage: DockStage = .normal
    /// Fixed clock for the countdown text; nil reads the current time at each draw.
    var now: Date?
    override var isFlipped: Bool { false }

    private var groups: [BubblePanel.UsageGroup] { BubblePanel.groups(readings.filter { !$0.hoverOnly }) }

    override func draw(_ dirtyRect: NSRect) {
        switch stage {
        case .normal: drawNormalMeters()
        case .compact: drawCompactMeters()
        case .pinchedPlus, .pinched, .micro: drawPinchedMeters()
        case .hidden, .pinchedStatsOnly: break
        }
    }

    // MARK: Normal usage columns

    private func drawNormalMeters() {
        let height = bounds.height
        let groups = self.groups
        let count = groups.count + (spark == nil ? 0 : 1)
        guard count > 0 else { return }
        let now = self.now ?? Date()
        let layout = BubblePanel.normalLayout(height: height, count: count)
        guard bounds.width >= layout.width - 0.5 else { return }
        let s = min(1.16, height / 50)
        let palette = docksidePalette
        let small = NSFont.monospacedDigitSystemFont(ofSize: 9.5 * s, weight: .medium)
        for (index, group) in groups.enumerated() {
            let x = layout.inset + CGFloat(index) * (layout.columnWidth + layout.gap)
            if index > 0 {
                CockpitDraw.divider(at: x - layout.gap / 2, height: height, scale: s, color: palette.border)
            }
            guard let lead = group.lead else { continue }
            let heading = NSRect(x: x, y: height - 29 * s, width: 14 * s, height: 24 * s)
            if group.icon == nil {
                let mark = NSRect(x: x + 2 * s, y: heading.midY - 3.5 * s, width: 7 * s, height: 7 * s)
                group.markerColor(palette).setFill()
                NSBezierPath(ovalIn: mark).fill()
            } else {
                drawAccountLabel(group, in: heading, font: small, color: palette.primary,
                                 iconBottom: heading.minY)
            }
            let number = NSRect(x: x + 16 * s, y: heading.minY, width: layout.columnWidth - 16 * s,
                                height: heading.height)
            let font = fittedMeterFont("100%", width: number.width, size: 20 * s, weight: .bold)
            drawText(lead.percentageText(at: now), in: number, font: font,
                     color: lead.share(at: now) == nil ? palette.secondary : palette.primary, alignment: .right)

            let bar = NSRect(x: x, y: height - 34 * s, width: layout.columnWidth, height: 5 * s)
            drawWeeklyBar(lead, in: bar, at: now, palette: palette, scale: s)
            if let fiveHour = group.fiveHour {
                let label = group.weekly == nil ? "5h" : "5h " + fiveHour.percentageText(at: now)
                drawText(label,
                         in: NSRect(x: x, y: height - 47 * s, width: layout.columnWidth, height: 12 * s),
                         font: small, color: palette.secondary)
            }
            let banked = lead.availableResets(at: now).count
            if banked > 0 {
                let text = "↻\(banked)"
                let usedWidth = group.fiveHour == nil ? 0 : ceil(textSize("5h 100%", font: small).width) + 2 * s
                let badge = NSRect(x: x + usedWidth, y: height - 47 * s,
                                   width: layout.columnWidth - usedWidth, height: 12 * s)
                let font = fittedMeterFont(text, width: badge.width, size: small.pointSize, weight: .semibold)
                drawText(text, in: badge, font: font, color: palette.secondary, alignment: .right)
            }
        }
        if let spark {
            let x = layout.inset + CGFloat(groups.count) * (layout.columnWidth + layout.gap)
            if !groups.isEmpty {
                CockpitDraw.divider(at: x - layout.gap / 2, height: height, scale: s, color: palette.border)
            }
            SparkDrawing.compact(spark, in: NSRect(x: x, y: 0, width: layout.columnWidth, height: height),
                                 scale: s, palette: palette, icon: BubblePanel.AccountIcon.images[.spark])
        }
    }

    private func drawWeeklyBar(_ reading: UsageReading, in bar: NSRect, at now: Date,
                               palette: DocksidePalette, scale: CGFloat) {
        let color = meterFillColor(for: reading, palette: palette)
        let share = reading.share(at: now) ?? 0
        let radius = roundsUsageBars ? bar.height / 2 : 0
        let segments = theme == .ticks ? 10 : theme == .pixel ? 12 : 1
        let step = bar.width / CGFloat(segments)
        for index in 0..<segments {
            let width = step - (index + 1 < segments ? scale : 0)
            let segment = NSRect(x: bar.minX + CGFloat(index) * step, y: bar.minY,
                                 width: width, height: bar.height)
            let value = min(1, max(0, (bar.width * share - CGFloat(index) * step) / width))
            CockpitDraw.fillBar(segment, fraction: value, radius: radius, lit: color, ghost: palette.ghost(color))
        }
        if let pace = reading.pace(at: now) {
            let x = min(bar.maxX - scale, max(bar.minX + scale, bar.minX + bar.width * pace))
            let from = NSPoint(x: x, y: bar.minY - scale)
            let to = NSPoint(x: x, y: bar.maxY + scale)
            CockpitDraw.roundTick(from: from, to: to, width: 2.6 * scale, color: .black.withAlphaComponent(0.56))
            CockpitDraw.roundTick(from: from, to: to, width: 1.4 * scale, color: .white)
        }
    }

    @discardableResult
    private func drawAccountLabel(_ group: BubblePanel.UsageGroup, in rect: NSRect, font: NSFont,
                                  color: NSColor, iconBottom: CGFloat, centered: Bool = false) -> CGFloat {
        if let icon = group.icon, let image = BubblePanel.AccountIcon.images[icon] {
            let scale = BubblePanel.scale(bounds.height)
            let fitHeight = rect.width * image.size.height / image.size.width
            let targetHeight = min(BubblePanel.AccountIcon.height * scale, fitHeight, rect.height)
            let top = min(rect.midY + targetHeight / 2, bounds.maxY - BubblePanel.AccountIcon.topInset * scale)
            let iconHeight = min(targetHeight, top - iconBottom)
            let iconWidth = iconHeight * image.size.width / image.size.height
            if iconHeight > 0, iconWidth <= rect.width {
                let x = centered ? rect.midX - iconWidth / 2 : rect.minX
                let iconRect = NSRect(x: x, y: top - iconHeight, width: iconWidth, height: iconHeight)
                if let tint = group.iconTint(docksidePalette) {
                    SparkDrawing.drawTinted(image, in: iconRect, color: tint)
                } else {
                    image.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1,
                               respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                }
                return ceil(iconWidth)
            }
        }
        drawText(group.name, in: rect, font: font, color: color, alignment: centered ? .center : .left)
        return min(rect.width, ceil(textSize(group.name, font: font).width))
    }

    private var roundsUsageBars: Bool { theme == .glass || theme == .ticks }

    // MARK: Compact: one cell per account, twin vertical bars

    private func drawCompactMeters() {
        let now = self.now ?? Date()
        let groups = self.groups
        let count = groups.count
        let height = bounds.height
        let scale = BubblePanel.scale(height)
        let palette = docksidePalette
        if let spark {
            let width = BubblePanel.compactCellWidth
            let center = count == 0 ? bounds.midX : bounds.maxX - 8 - width / 2
            let cell = NSRect(x: center - width / 2, y: 0, width: width, height: height)
            SparkDrawing.compact(spark, in: cell, scale: scale, palette: palette, icon: BubblePanel.AccountIcon.images[.spark])
        }
        let accountWidth = bounds.width - (spark == nil ? 0 : BubblePanel.compactSparkWidth)
        guard let layout = BubblePanel.compactMeterLayout(available: accountWidth, count: count) else { return }
        let verticalInset = min(4, height * 0.07)
        let nameFont = NSFont.systemFont(ofSize: min(11, max(7.5, layout.meterWidth * 0.22)), weight: .medium)
        let percentFont = NSFont.monospacedDigitSystemFont(
            ofSize: min(12, max(8, layout.meterWidth * 0.22)), weight: .semibold)
        let nameHeight = max(fontHeight(nameFont), BubblePanel.AccountIcon.height * scale)
        let percentHeight = fontHeight(percentFont)
        let labelGap = max(1, height * 0.018)
        let nameY = height - BubblePanel.AccountIcon.topInset * scale - nameHeight
        let percentY = nameY - labelGap - percentHeight
        let meterGap = max(1, height * 0.02)
        let barHeight = max(0, percentY - meterGap - verticalInset)
        guard barHeight > 0 else { return }
        let stack = BubblePanel.compactStackLayout(meterWidth: layout.meterWidth)
        let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
        let barY = (verticalInset / pixel).rounded() * pixel
        let barTop = ((verticalInset + barHeight) / pixel).rounded() * pixel

        for index in 0..<(spark == nil ? count - 1 : count) {
            let gap = index == count - 1 ? BubblePanel.compactSparkGap : layout.gap
            let x = layout.inset + CGFloat(index + 1) * layout.meterWidth + CGFloat(index) * layout.gap + gap / 2
            let separator = NSBezierPath()
            separator.lineWidth = theme == .material ? 0.5 : 0.75
            separator.move(to: NSPoint(x: x, y: verticalInset))
            separator.line(to: NSPoint(x: x, y: height - verticalInset))
            palette.border.setStroke()
            separator.stroke()
        }

        for (index, group) in groups.enumerated() {
            let cellX = layout.inset + CGFloat(index) * (layout.meterWidth + layout.gap)
            let cell = NSRect(x: cellX, y: 0, width: layout.meterWidth, height: height)
            drawAccountLabel(group, in: NSRect(x: cell.minX, y: nameY, width: cell.width, height: nameHeight),
                             font: nameFont, color: palette.primary, iconBottom: nameY, centered: true)

            // "64 72": five-hour in its tint, weekly beside it; a single window is one number.
            let tint = palette.fiveHour(group.barProvider)
            let rich = palette.provider(group.barProvider)
            var pieces: [(String, NSColor)] = []
            if let fiveHour = group.fiveHour, group.weekly != nil {
                pieces.append((Self.bare(fiveHour.percentageText(at: now)), palette.usageText(group.barProvider, fiveHour: true)))
            }
            if let lead = group.weekly ?? group.fiveHour {
                let single = group.fiveHour == nil || group.weekly == nil
                let color = single && theme != .material
                    ? palette.usageText(group.barProvider, fiveHour: lead.isFiveHour) : palette.primary
                pieces.append((single ? lead.percentageText(at: now) : Self.bare(lead.percentageText(at: now)),
                               color))
            }
            let space: CGFloat = 4
            let widths = pieces.map { ceil(textSize($0.0, font: percentFont).width) }
            var cursor = cell.midX - (widths.reduce(0, +) + space * CGFloat(max(0, pieces.count - 1))) / 2
            for (piece, width) in zip(pieces, widths) {
                drawText(piece.0, in: NSRect(x: cursor, y: percentY, width: width + 1, height: percentHeight),
                         font: percentFont, color: piece.1)
                cursor += width + space
            }

            // Every cell's stacks share one footprint on whole pixels: a pair splits it, a single fills it.
            var bars: [(UsageReading, CGFloat, NSColor)] = []
            if let fiveHour = group.fiveHour {
                bars.append((fiveHour, group.weekly == nil ? stack.span : stack.fiveHour, tint))
            }
            if let weekly = group.weekly {
                bars.append((weekly, group.fiveHour == nil ? stack.span : stack.weekly, rich))
            }
            var barX = ((cell.midX - stack.span / 2) / pixel).rounded() * pixel
            for (reading, width, color) in bars {
                let track = NSRect(x: barX, y: barY, width: width, height: barTop - barY)
                drawCompactBar(reading, color: color, in: track, pixel: pixel, now: now, palette: palette)
                barX += width + stack.gap
            }
        }
    }

    private static func bare(_ percent: String) -> String {
        percent.hasSuffix("%") ? String(percent.dropLast()) : percent
    }

    private func drawCompactBar(_ reading: UsageReading, color: NSColor, in track: NSRect,
                                pixel: CGFloat, now: Date, palette: DocksidePalette) {
        let share = reading.share(at: now) ?? 0
        let radius = min(track.width / 2, reading.isFiveHour ? 2.5 : 3)
        CockpitDraw.clipping(to: track, radius: radius) {
            palette.ghost(color).setFill()
            track.fill()
            guard share > 0 else { return }
            let fill = NSRect(x: track.minX, y: track.minY, width: track.width, height: track.height * share)
            color.setFill()
            fill.fill()
            let capHeight = min(1.5, fill.height)
            DocksidePalette.mix(color, .white, 0.45).setFill()
            NSRect(x: fill.minX, y: fill.maxY - capHeight, width: fill.width, height: capHeight).fill()
        }
        if let pace = reading.pace(at: now) {
            let tickHeight = min(1.5, track.height)
            let desiredY = track.minY + track.height * pace - tickHeight / 2
            let tickY = min(track.maxY - tickHeight, max(track.minY, (desiredY / pixel).rounded() * pixel))
            palette.primary.setFill()
            NSRect(x: track.minX - 1, y: tickY, width: track.width + 2, height: tickHeight).fill()
        }
    }

    // MARK: Pinched and micro

    private func drawPinchedMeters() {
        let groups = self.groups
        let count = groups.count + (spark == nil ? 0 : 1)
        guard count > 0 else { return }
        let now = self.now ?? Date()
        let palette = docksidePalette
        if stage == .micro {
            let step = min(7, max(0, (bounds.height - 10) / CGFloat(count)))
            for (index, group) in groups.enumerated() {
                let center = bounds.midY + (CGFloat(count - 1) / 2 - CGFloat(index)) * step
                let rows: [(UsageReading?, NSRect)] = [
                    (group.fiveHour, NSRect(x: bounds.midX - 6, y: center + 0.25, width: 12, height: min(1.5, step / 2))),
                    (group.weekly, NSRect(x: bounds.midX - 6, y: center - 1.75, width: 12, height: min(2, step / 2)))
                ]
                for case (let reading?, let rect) in rows {
                    drawMeter(reading, in: rect, at: now, dockHeight: bounds.height,
                              palette: palette, theme: .material, showsPace: false)
                    if let pace = reading.pace(at: now) {
                        palette.primary.setFill()
                        NSRect(x: rect.minX + rect.width * pace - 0.25, y: rect.minY - 0.5,
                               width: 0.5, height: rect.height + 1).fill()
                    }
                }
            }
            if let spark {
                let center = bounds.midY - CGFloat(count - 1) / 2 * step
                SparkDrawing.micro(spark, center: NSPoint(x: bounds.midX, y: center), palette: palette)
            }
            return
        }

        var start: CGFloat = 5
        let available = readings.lazy.filter { !$0.hoverOnly }
        if stage == .pinchedPlus, let hero = available.max(by: { ($0.share(at: now) ?? -1) < ($1.share(at: now) ?? -1) }) {
            let cell = NSRect(x: 5, y: bounds.midY, width: 38, height: 17)
            let heroColor = palette.usageText(hero.barProvider, fiveHour: hero.isFiveHour)
            drawText(hero.percentageText(at: now), in: cell,
                     font: fittedMeterFont("100%", width: cell.width, size: 14, weight: .bold),
                     color: heroColor, alignment: .center)
            drawText(heroTag(hero), in: NSRect(x: 5, y: bounds.midY - 12, width: 38, height: 11),
                     font: .systemFont(ofSize: 8, weight: .medium), color: palette.secondary, alignment: .center)
            palette.border.setFill()
            NSRect(x: 45, y: 10, width: 0.5, height: max(0, bounds.height - 20)).fill()
            start = 48
        }
        let accountWidth = bounds.width - (spark == nil ? 0 : BubblePanel.pinchedSparkWidth)
        if let spark {
            let center = groups.isEmpty ? bounds.midX : accountWidth + BubblePanel.pinchedSparkWidth / 2 - 1
            SparkDrawing.pinched(spark, center: NSPoint(x: center, y: bounds.midY),
                                 height: max(0, bounds.height - 18), palette: palette)
        }
        guard !groups.isEmpty else { return }
        let step = max(0, (accountWidth - start - 5) / CGFloat(groups.count))
        let pair = min(7, max(0, step - 1.5))
        let fiveWidth = pair * 2 / 7, gap = pair / 7, weekWidth = pair * 4 / 7
        for (index, group) in groups.enumerated() {
            let left = start + CGFloat(index) * step + (step - pair) / 2
            if let fiveHour = group.fiveHour {
                drawVertical(fiveHour, color: palette.fiveHour(group.barProvider), x: left + fiveWidth / 2, y: 9,
                             height: max(0, bounds.height - 18), width: fiveWidth, now: now,
                             overhang: fiveWidth + 1.5)
            }
            if let weekly = group.weekly {
                drawVertical(weekly, color: palette.provider(group.barProvider),
                             x: left + fiveWidth + gap + weekWidth / 2, y: 9,
                             height: max(0, bounds.height - 18), width: weekWidth, now: now,
                             overhang: weekWidth + 1.5)
            }
        }
    }

    private func drawVertical(_ reading: UsageReading, color: NSColor, x: CGFloat, y: CGFloat, height: CGFloat,
                              width: CGFloat, now: Date, overhang: CGFloat) {
        let palette = docksidePalette
        let share = reading.share(at: now) ?? 0
        palette.ghost(color).setFill()
        NSRect(x: x - width / 2, y: y, width: width, height: height).fill()
        color.setFill()
        NSRect(x: x - width / 2, y: y, width: width, height: height * share).fill()
        if share >= 0.9 {
            NSRect(x: x - width / 2, y: y + height + 2, width: width, height: 1).fill()
        }
        if let pace = reading.pace(at: now), overhang > 0 {
            palette.primary.setFill()
            NSRect(x: x - overhang / 2, y: y + height * pace - 0.5, width: overhang, height: 1).fill()
        }
    }

    private func heroTag(_ reading: UsageReading) -> String {
        let window = reading.isFiveHour ? "5H" : "WK"
        switch reading.provider {
        case .claude: return "CL " + window
        case .codex: return "CDX"
        case .gemini: return "GEM"
        case .grok: return "GRK"
        case .deepseek: return "DSK"
        case .openrouter: return "OR"
        case .feed:
            let name = BubblePanel.baseName(reading)
            let prefix = String(name.prefix(2)).uppercased()
            return reading.duration == nil ? prefix : prefix + " " + window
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
    if reading.hoverOnly { return palette.fable }
    return reading.isFiveHour ? palette.fiveHour(reading.barProvider) : palette.provider(reading.barProvider)
}
