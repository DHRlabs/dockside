import AppKit

@MainActor
final class SystemStatsView: NSView {
    enum Metric: Int, CaseIterable {
        case cpu, gpu, ram, temperature

        var preference: DocksideSettings.Toggle {
            switch self {
            case .cpu: .cpu
            case .gpu: .gpu
            case .ram: .ram
            case .temperature: .temperature
            }
        }

        var label: String {
            switch self {
            case .cpu: "CPU"
            case .gpu: "GPU"
            case .ram: "RAM"
            case .temperature: "TEMP"
            }
        }
    }

    private var reading: SystemStatsReading?
    private var theme = DocksideTheme.material
    private var stage = DockStage.normal
    private var temperatureUnit = TemperatureUnit.system.resolved()
    private var location: DockLocation?
    private var animationTimer: Timer?
    private var engagementTimer: Timer?
    private var nextEngagementAt: TimeInterval?
    private var pinnedSince: [Metric: TimeInterval] = [:]
    private var swapStartedAt: TimeInterval?
    private var sustainedThrashCount = 0
    private var history = MinuteSamples<SystemStatsReading>()
    private var metrics = Metric.allCases
    private var showsComet = true
    private var showsPeak = true
    private let hoverPanel = StatsHoverPanel()
    private var hoverGeneration = 0
    private var hoverTimer: Timer?
    private var topAppsTimer: Timer?
    private var topAppRows: [Metric: [StatsOverlayView.AppRow]] = [:]
    private var closeTimer: Timer?
    /// Where the pointer is; replaced in checks that cannot move the real one.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    /// The pointer position when the zoom last changed; a pointer that has not moved since is not leaving.
    private var zoomPointer: NSPoint?
    private var occlusionObserver: NSObjectProtocol?
    private var displayOptionsObserver: NSObjectProtocol?

    private static let engageAfter = 5.0
    private static let pinnedPercent = 99.5
    private static let cometInterval = 1.0 / 24.0
    private static let cometLap = 1.6
    private static let normalCells: [CGFloat] = [58, 58, 122, 56]
    private static let compactCells: [CGFloat] = [45, 45, 105, 45]
    private static let thermalFloor = 25.0, thermalCeiling = 100.0
    private static let cometGradient = NSGradient(starting: NSColor.white.withAlphaComponent(0.75),
                                                  ending: NSColor.white.withAlphaComponent(0))
    private var memory: MemoryGauge {
        MemoryGauge(reading: reading, sustainedThrashCount: sustainedThrashCount)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityLabel("System stats")
        updateAccessibilityValue()
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.visibilityChanged() }
        }
        hoverPanel.onHover = { [weak self] inside in
            if inside { self?.closeTimer?.invalidate() } else { self?.scheduleHoverClose() }
        }
        hoverPanel.onZoomChange = { [weak self] in self?.hoverZoomChanged() }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let displayOptionsObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver) }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }

    func setSettings(_ settings: DocksideSettings) {
        let enabled = settings.enabled(.systemStats)
        let visible = enabled ? Metric.allCases.filter { settings.enabled($0.preference) } : []
        let comet = settings.enabled(.comet)
        let peak = settings.enabled(.peak)
        guard metrics != visible || showsComet != comet || showsPeak != peak else { return }
        if metrics != visible { dismissHover() }
        if showsComet != comet || metrics != visible { pinnedSince.removeAll() }
        metrics = visible
        showsComet = comet
        showsPeak = peak
        if metrics.isEmpty {
            reading = nil
            clearHistory()
        }
        updateAccessibilityValue()
        visibilityChanged()
    }

    private func cellSpan(compact: Bool) -> CGFloat {
        guard !metrics.isEmpty else { return 0 }
        let cells = compact ? Self.compactCells : Self.normalCells
        let inset: CGFloat = compact ? 10 : 12
        let gutter: CGFloat = compact ? 10 : 18
        return 2 * inset + CGFloat(metrics.count - 1) * gutter + metrics.reduce(0) { $0 + cells[$1.rawValue] }
    }

    func width(for height: CGFloat, compact: Bool) -> CGFloat { height / 50 * cellSpan(compact: compact) }

    func update(_ reading: SystemStatsReading) {
        self.reading = reading
        let now = ProcessInfo.processInfo.systemUptime
        for metric in [Metric.cpu, .gpu] where showsComet && metrics.contains(metric) {
            if (value(metric) ?? 0) < Self.pinnedPercent {
                pinnedSince[metric] = nil
            } else if pinnedSince[metric] == nil {
                pinnedSince[metric] = now
            }
        }
        let at = reading.sampledAt
        if let last = history.last, at < last.at { clearHistory() }
        if let last = history.last, at.timeIntervalSince(last.at) > 30 { sustainedThrashCount = 0 }
        if !memory.isThrashingSample {
            sustainedThrashCount = 0
        } else if history.last?.at != at {
            sustainedThrashCount = min(3, sustainedThrashCount + 1)
        }
        history.append(reading, at: at)
        updateAccessibilityValue()
        visibilityChanged()
        if hoverPanel.isVisible { refreshHover() }
    }

    func peakPercent(for metric: Metric) -> Double? {
        let now = reading?.sampledAt ?? Date()
        return history.samples(at: now).compactMap { value(metric, in: $0.value) }.max()
    }

    private func clearHistory() {
        history.removeAll()
        sustainedThrashCount = 0
    }

    func setTheme(_ theme: DocksideTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        hoverPanel.setTheme(theme)
        dismissHover()
        visibilityChanged()
    }

    func setStage(_ stage: DockStage, location: DockLocation?) {
        self.location = location
        guard self.stage != stage else {
            if location == nil { dismissHover() }
            else if hoverPanel.isVisible { refreshHover() }
            return
        }
        self.stage = stage
        dismissHover()
        visibilityChanged()
    }

    func setTemperatureUnit(_ unit: TemperatureUnit) {
        let resolved = unit.resolved()
        guard temperatureUnit != resolved else { return }
        temperatureUnit = resolved
        updateAccessibilityValue()
        if hoverPanel.isVisible { refreshHover() }
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibilityChanged() }
            }
        }
        visibilityChanged()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        visibilityChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityChanged()
    }

    func dismissHover() {
        hoverGeneration += 1
        hoverTimer?.invalidate()
        hoverTimer = nil
        closeTimer?.invalidate()
        closeTimer = nil
        zoomPointer = nil
        topAppsTimer?.invalidate()
        topAppsTimer = nil
        topAppRows.removeAll()
        hoverPanel.orderOut(nil)
    }

    /// The pointer left the strip or the overlay: close after a beat unless it went back over either.
    private func scheduleHoverClose() {
        closeTimer?.invalidate()
        guard hoverPanel.isVisible else { return }
        closeTimer = Timer.scheduledTimer(withTimeInterval: 0.24, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeHoverIfAway() }
        }
    }

    /// A pointer still over the strip or the overlay keeps it open, as does one that has not moved since the
    /// overlay changed size under it; only a pointer that has really left closes it.
    private func closeHoverIfAway() {
        guard hoverPanel.isVisible else { return }
        let pointer = pointerLocation()
        let strip = window.map { $0.convertToScreen(convert(bounds, to: nil)) } ?? .zero
        if hoverPanel.frame.contains(pointer) || strip.contains(pointer) { return }
        if let zoomPointer, zoomPointer == pointer {
            closeTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.closeHoverIfAway() }
            }
            return
        }
        dismissHover()
    }

    /// The overlay changed size (zoom in, zoom out, or Esc). A pointer that was over the strip or overlay before the
    /// resize keeps it open until the pointer moves; one already outside, or a close already pending, still dismisses.
    private func hoverZoomChanged() {
        let pointer = pointerLocation()
        let strip = window.map { $0.convertToScreen(convert(bounds, to: nil)) } ?? .zero
        if hoverPanel.frame.contains(pointer) || strip.contains(pointer) || zoomPointer == pointer {
            zoomPointer = pointer
            closeTimer?.invalidate()
            closeTimer = nil
        } else {
            zoomPointer = nil
            if closeTimer?.isValid != true { scheduleHoverClose() }
        }
        if hoverPanel.isVisible, let window, let location {
            hoverPanel.place(at: window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.maxY), to: nil)),
                             location: location)
        }
    }

    private var availableForEffects: Bool {
        window?.isVisible == true && window?.occlusionState.contains(.visible) == true
            && bounds.width > 0 && !isHiddenOrHasHiddenAncestor
    }

    func refreshGlassAppearance() { hoverPanel.refreshGlassAppearance() }

    func visibilityChanged(reset: Bool = false) {
        if reset {
            pinnedSince.removeAll()
            clearHistory()
            updateAccessibilityValue()
        }
        let visible = availableForEffects && !reset
        if !visible { dismissHover() }
        updateAnimations(now: ProcessInfo.processInfo.systemUptime,
                         allowsMotion: visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        needsDisplay = true
    }

    private func updateAnimations(now: TimeInterval, allowsMotion: Bool) {
        let deadlines = allowsMotion ? pinnedSince.values.map { $0 + Self.engageAfter } : []
        scheduleEngagement(at: deadlines.filter { $0 > now }.min(), now: now)
        if allowsMotion, metrics.contains(.ram), stage.rawValue >= DockStage.compact.rawValue, memory.isWriting {
            if swapStartedAt == nil { swapStartedAt = now }
        } else {
            swapStartedAt = nil
        }
        let interval: TimeInterval? = if deadlines.contains(where: { $0 <= now }) {
            Self.cometInterval
        } else {
            swapStartedAt == nil ? nil : 1
        }
        guard animationTimer?.timeInterval != interval else { return }
        animationTimer?.invalidate()
        animationTimer = interval.map { interval in
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    if let self { self.refreshAnimation() }
                    else { timer.invalidate() }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }

    private func scheduleEngagement(at deadline: TimeInterval?, now: TimeInterval) {
        guard deadline != nextEngagementAt else { return }
        engagementTimer?.invalidate()
        engagementTimer = nil
        nextEngagementAt = deadline
        guard let deadline else { return }
        let timer = Timer(timeInterval: deadline - now, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.engagementTimer = nil
                self.nextEngagementAt = nil
                self.visibilityChanged()
            }
        }
        engagementTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshAnimation() {
        guard availableForEffects, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            visibilityChanged()
            return
        }
        if stage == .micro {
            needsDisplay = true
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        for metric in pinnedSince.keys where cometPhase(metric, now: now) != nil {
            setNeedsDisplay(cell(metric))
        }
        if swapStartedAt != nil, metrics.contains(.ram) { setNeedsDisplay(cell(.ram)) }
    }

    private func value(_ metric: Metric) -> Double? { value(metric, in: reading) }

    private func value(_ metric: Metric, in reading: SystemStatsReading?) -> Double? {
        switch metric {
        case .cpu: reading?.cpuPercent
        case .gpu: reading?.gpuPercent
        case .ram: reading?.memoryPercent
        case .temperature: reading?.temperatureCelsius
        }
    }

    private func fraction(_ metric: Metric) -> Double {
        min(1, max(0, (value(metric) ?? 0) / 100))
    }

    private var thermalFraction: Double {
        guard let celsius = value(.temperature) else { return 0 }
        return min(1, max(0, (celsius - Self.thermalFloor) / (Self.thermalCeiling - Self.thermalFloor)))
    }

    private func valueText(_ metric: Metric) -> String {
        switch metric {
        case .ram: memory.ssdCaption
        case .temperature: temperatureUnit.formatted(value(metric))
        case .cpu, .gpu: value(metric).map { "\(Int($0.rounded()))%" } ?? "--"
        }
    }

    /// CPU and GPU warm as load rises. RAM and TEMP use telemetry colors.
    private func accent(_ metric: Metric, palette: DocksidePalette) -> NSColor {
        switch metric {
        case .ram: return palette.memory(memory.stage)
        case .temperature:
            return palette.thermal(value(metric) ?? 62.5)
        case .cpu, .gpu:
            switch value(metric) ?? 0 {
            case Self.pinnedPercent...: return palette.memory(.flooded)
            case 92...: return palette.memory(.spilling)
            case 80...: return palette.memory(.full)
            default: return metric == .cpu ? palette.cpu : palette.gpu
            }
        }
    }

    private func valueColor(_ metric: Metric, palette: DocksidePalette) -> NSColor {
        value(metric) == nil ? palette.tertiary : palette.primary
    }

    private func cell(_ metric: Metric) -> NSRect {
        guard let index = metrics.firstIndex(of: metric) else { return .zero }
        if stage.rawValue >= DockStage.compact.rawValue {
            let compact = stage == .compact
            let widths = compact ? Self.compactCells : Self.normalCells
            let pad: CGFloat = compact ? 10 : 12
            let gutter: CGFloat = compact ? 10 : 18
            let scale = bounds.width / cellSpan(compact: compact)
            let x = pad + CGFloat(index) * gutter + metrics.prefix(index).reduce(0) { $0 + widths[$1.rawValue] }
            return NSRect(x: x * scale, y: 0, width: widths[metric.rawValue] * scale, height: bounds.height)
        }
        let width = bounds.width / CGFloat(metrics.count)
        return NSRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0, !metrics.isEmpty else { return }
        let palette = docksidePalette
        if stage == .micro {
            for (index, metric) in metrics.enumerated() {
                let y = bounds.midY + (CGFloat(metrics.count - 1) / 2 - CGFloat(index)) * min(7, bounds.height / 6)
                drawRail(metric, in: NSRect(x: bounds.midX - 6, y: y - 1, width: 12, height: 2), palette: palette)
            }
        } else if stage.rawValue < DockStage.compact.rawValue {
            drawVerticalMeters(palette)
        } else {
            let s = min(1.25, max(0.9, bounds.height / 50))
            for (left, right) in zip(metrics, metrics.dropFirst()) {
                let center = (cell(left).maxX + cell(right).minX) / 2
                CockpitDraw.divider(at: center, height: bounds.height, scale: s, color: palette.border)
            }
            for metric in metrics where needsToDraw(cell(metric)) {
                drawCockpit(metric, scale: s, palette: palette)
            }
        }
    }

    // MARK: Cockpit cells

    private func drawCockpit(_ metric: Metric, scale s: CGFloat, palette: DocksidePalette) {
        let cell = cell(metric)
        let top = NSRect(x: cell.minX, y: 30 * s, width: cell.width, height: 16.5 * s)
        let band = NSRect(x: cell.minX, y: 20 * s, width: cell.width, height: 7 * s)
        switch metric {
        case .cpu, .gpu: drawGauge(metric, in: cell, top: top, band: band, scale: s, palette: palette)
        case .ram: drawMemoryTank(in: cell, scale: s, palette: palette)
        case .temperature: drawThermometer(in: cell, top: top, band: band, scale: s, palette: palette)
        }
    }

    private func captionRect(in cell: NSRect, scale s: CGFloat) -> NSRect {
        NSRect(x: cell.minX, y: 3 * s, width: cell.width, height: 11 * s)
    }

    private func drawLabel(_ text: String, in cell: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        drawText(text, in: captionRect(in: cell, scale: s),
                 font: meterFont(10 * s, .semibold), color: palette.secondary, alignment: .center)
    }

    private func drawGauge(_ metric: Metric, in cell: NSRect, top: NSRect, band: NSRect,
                           scale s: CGFloat, palette: DocksidePalette) {
        let color = accent(metric, palette: palette)
        let fraction = fraction(metric)
        let peak = (showsPeak ? peakPercent(for: metric) : nil).flatMap { peak in
            value(metric).flatMap { peak >= $0 + 3 ? peak / 100 : nil }
        }
        if theme == .material {
            drawUtilization(metric, in: top, size: 13.5 * s, palette: palette)
            let rail = NSRect(x: band.minX, y: band.midY - 2 * s, width: band.width, height: 4 * s)
            CockpitDraw.fillBar(rail, fraction: fraction, radius: 0, lit: color, ghost: palette.ghost(color))
            if let peak {
                let x = rail.minX + rail.width * peak
                color.withAlphaComponent(0.4).setFill()
                NSRect(x: rail.minX + rail.width * fraction, y: rail.minY, width: rail.width * (peak - fraction),
                       height: rail.height).fill()
                palette.primary.setFill()
                NSRect(x: min(rail.maxX - s, x) - s, y: rail.minY - 2 * s, width: 2 * s, height: 8 * s).fill()
            }
            if let phase = cometPhase(metric), fraction > 0 {
                let head = phase * 1.22
                let from = max(0, head - 0.22), to = min(fraction, head)
                if to > from {
                    Self.cometGradient?.draw(in: NSRect(x: rail.minX + rail.width * from, y: rail.minY,
                                                       width: rail.width * (to - from), height: rail.height), angle: 180)
                }
            }
            drawLabel(metric.label, in: cell, scale: s, palette: palette)
        } else {
            let center = CGPoint(x: cell.midX, y: cell.midY)
            let outer = min((cell.width - 3) / 2, cell.height / 2 - 3 * s)
            guard outer > 0 else { return }
            let textScale = min(s, outer / 21.5)
            let thickness = 3.6 * textScale
            let atFullLoad = (value(metric) ?? 0) >= Self.pinnedPercent
            drawOrbit(center: center, outer: outer, thickness: thickness, fraction: atFullLoad ? 1 : fraction,
                      peak: peak, comet: cometPhase(metric), color: color, palette: palette)
            let inner = outer - thickness
            let dy = 10 * textScale
            let chord = 2 * sqrt(inner * inner - dy * dy) - 1 * textScale
            let label = NSRect(x: center.x - chord / 2, y: center.y + textScale,
                               width: chord, height: 9 * textScale)
            drawText(metric.label, in: label, font: meterFont(7 * textScale, .semibold),
                     color: palette.secondary, alignment: .center)
            let text = NSRect(x: label.minX, y: center.y - 13 * textScale, width: chord, height: 15 * textScale)
            drawUtilization(metric, in: text, size: 12.5 * textScale, omitFullSuffix: true, palette: palette)
        }
    }

    private func drawUtilization(_ metric: Metric, in rect: NSRect, size: CGFloat, omitFullSuffix: Bool = false,
                                 palette: DocksidePalette) {
        guard let value = value(metric) else {
            drawText("--", in: rect, font: meterFont(size, .bold),
                     color: palette.tertiary, alignment: .center)
            return
        }
        let digits = String(Int(value.rounded()))
        if omitFullSuffix, value >= Self.pinnedPercent {
            drawText("100", in: rect, font: fittedMeterFont("100", width: rect.width, size: size, weight: .bold),
                     color: palette.primary, alignment: .center)
            return
        }
        let suffix = meterFont(size * (8.5 / 13.5), .semibold)
        let suffixWidth = ceil(textSize("%", font: suffix).width)
        let font = fittedMeterFont(digits, width: max(5, rect.width - suffixWidth), size: size, weight: .bold)
        let digitsWidth = ceil(textSize(digits, font: font).width)
        let x = rect.midX - (digitsWidth + suffixWidth) / 2
        drawText(digits, in: NSRect(x: x, y: rect.minY, width: digitsWidth, height: rect.height),
                 font: font, color: palette.primary)
        drawText("%", in: NSRect(x: x + digitsWidth, y: rect.minY, width: suffixWidth,
                                 height: rect.height - (font.ascender - suffix.ascender)),
                 font: suffix, color: palette.secondary)
    }

    private func drawOrbit(center: CGPoint, outer: CGFloat, thickness: CGFloat, fraction: Double, peak: Double?,
                           comet: Double?, color: NSColor, palette: DocksidePalette) {
        let radius = outer - thickness / 2
        let halfGap = 5.0
        let halfSweep = 180 - 2 * halfGap

        // Each half gets exactly half of the utilization range. Butt caps keep both gaps open.
        func angle(_ progress: Double, half: Int) -> CGFloat {
            90 - halfGap - Double(half) * 180 - (2 * progress - Double(half)) * halfSweep
        }

        func trace(_ start: Double, _ end: Double, width: CGFloat, color: NSColor) {
            color.setStroke()
            for half in 0..<2 {
                let lower = Double(half) / 2
                let from = max(start, lower), to = min(end, lower + 0.5)
                guard to > from else { continue }
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: radius, startAngle: angle(from, half: half),
                               endAngle: angle(to, half: half), clockwise: true)
                path.lineWidth = width
                path.lineCapStyle = .butt
                path.stroke()
            }
        }

        let rim = outer + thickness * 0.35
        let orbit = NSBezierPath(ovalIn: NSRect(x: center.x - rim, y: center.y - rim, width: 2 * rim, height: 2 * rim))
        orbit.lineWidth = thickness * 0.23
        let atFullLoad = fraction == 1
        if atFullLoad {
            trace(0, 1, width: thickness * 2.3, color: color.withAlphaComponent(0.08))
            trace(0, 1, width: thickness * 1.7, color: color.withAlphaComponent(0.14))
        }
        color.withAlphaComponent(atFullLoad ? 0.65 : 0.24).setStroke()
        orbit.stroke()

        let base = comet == nil ? color : DocksidePalette.mix(color, .black, 0.25)
        trace(0, 1, width: thickness, color: palette.ghost(color))
        if let peak {
            trace(fraction, peak, width: thickness, color: color.withAlphaComponent(0.36))
        }
        trace(0, fraction, width: thickness, color: base)

        if let comet {
            let ember = DocksidePalette.mix(color, palette.memory(.spilling), 0.54)
            let segments = 9
            let step = 0.027
            for index in 0..<segments {
                let progress = Double(index + 1) / Double(segments)
                let tint = progress < 0.55
                    ? DocksidePalette.mix(base, ember, progress / 0.55)
                    : DocksidePalette.mix(ember, .white, (progress - 0.55) / 0.45)
                let start = comet - Double(segments - index) * step
                let end = start + step + 0.001
                trace(start, end, width: thickness, color: tint)
                if start < 0 {
                    trace(start + 1, end + 1, width: thickness, color: tint)
                }
            }
        }

        if let peak {
            let theta = angle(peak, half: peak <= 0.5 ? 0 : 1) * .pi / 180
            func point(_ distance: CGFloat) -> CGPoint {
                CGPoint(x: center.x + distance * cos(theta), y: center.y + distance * sin(theta))
            }
            CockpitDraw.roundTick(from: point(outer - 1.25 * thickness), to: point(rim + thickness * 0.23),
                                  width: thickness * 0.52, color: palette.primary)
        }
    }

    private func drawMemoryTank(in cell: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        let m = memory
        let stage = m.stage
        let color = palette.memory(stage)
        let horizontalScale = cell.width / 122
        let tank = NSRect(x: cell.minX, y: 16 * s, width: 50 * horizontalScale, height: 29 * s)
        let chute = NSRect(x: tank.maxX, y: 34 * s, width: 22 * horizontalScale, height: 6 * s)
        let ssd = NSRect(x: chute.maxX, y: tank.minY, width: cell.maxX - chute.maxX, height: tank.height)
        let writing = m.isWriting
        let swapColor = writing ? color : palette.parkedSwap
        let swapStroke = m.swap > 0 || writing ? swapColor : palette.secondary.withAlphaComponent(0.45)

        (writing ? color.withAlphaComponent(0.72) : palette.ghostWhite).setFill()
        chute.fill()
        if writing {
            let active = swapStartedAt.map { Int((ProcessInfo.processInfo.systemUptime - $0).rounded(.down)) % 3 }
            for index in 0..<3 {
                let x = chute.minX + chute.width * (CGFloat(index) + 0.5) / 3
                let chevron = NSBezierPath()
                chevron.move(to: NSPoint(x: x - 1.2 * s, y: chute.midY - 1.65 * s))
                chevron.line(to: NSPoint(x: x + 0.8 * s, y: chute.midY))
                chevron.line(to: NSPoint(x: x - 1.2 * s, y: chute.midY + 1.65 * s))
                chevron.lineWidth = 1.15 * s
                NSColor.white.withAlphaComponent(active == nil || active == index ? 1 : 0.58).setStroke()
                chevron.stroke()
            }
        }

        drawTank("RAM", in: tank, fraction: m.usedFraction, color: color, stroke: color, scale: s, palette: palette) { liquid in
            if stage == .packing, m.compressedFraction > 0 {
                let hatchHeight = min(liquid.height, (tank.height - 4.4 * s) * m.compressedFraction)
                let hatch = NSRect(x: liquid.minX, y: liquid.maxY - hatchHeight, width: liquid.width, height: hatchHeight)
                CockpitDraw.clipping(to: hatch, radius: 0) {
                    let lines = NSBezierPath()
                    for x in stride(from: hatch.minX - hatch.height, through: hatch.maxX, by: 3.4 * s) {
                        lines.move(to: NSPoint(x: x, y: hatch.minY))
                        lines.line(to: NSPoint(x: x + hatch.height, y: hatch.maxY))
                    }
                    lines.lineWidth = 1 * s
                    palette.ramCompressed.setStroke()
                    lines.stroke()
                }
            }
            if stage == .full || stage == .spilling || stage == .flooded {
                NSColor.white.setFill()
                NSRect(x: liquid.minX, y: liquid.maxY - min(liquid.height, 1.5 * s),
                       width: liquid.width, height: min(liquid.height, 1.5 * s)).fill()
            }
        }
        drawTank("SSD", in: ssd, fraction: m.ssdFraction, color: swapColor, stroke: swapStroke, scale: s,
                 palette: palette) { _ in }

        let verdict = captionRect(in: tank, scale: s)
        // A long stage label can borrow the otherwise empty space beneath the chute.
        let verdictWidth = tank.width + chute.width * 0.58
        let verdictRect = NSRect(x: tank.midX - verdictWidth / 2, y: verdict.minY,
                                 width: verdictWidth, height: verdict.height)
        let stageFont = fittedMeterFont(m.stageLabel, width: verdictWidth, size: 9.5 * s, weight: .heavy)
        drawText(m.stageLabel, in: verdictRect, font: stageFont, color: palette.legible(color), alignment: .center)

        let caption = captionRect(in: ssd, scale: s)
        let text = self.stage == .compact ? m.ssdCaption.replacingOccurrences(of: " · ", with: " ") : m.ssdCaption
        let font = fittedMeterFont(text, width: caption.width, size: 9.5 * s, weight: .bold)
        if let parked = m.parkedCaption {
            let prefix = String(text.dropLast(parked.count))
            let prefixWidth = ceil(textSize(prefix, font: font).width)
            let amountWidth = ceil(textSize(parked, font: font).width)
            let x = caption.midX - (prefixWidth + amountWidth) / 2
            drawText(prefix, in: NSRect(x: x, y: caption.minY, width: prefixWidth, height: caption.height),
                     font: font, color: palette.secondary)
            drawText(parked, in: NSRect(x: x + prefixWidth, y: caption.minY, width: amountWidth, height: caption.height),
                     font: font, color: palette.legible(swapColor))
        } else {
            let captionColor = writing || stage == .spilling || stage == .flooded ? palette.legible(color) : palette.secondary
            drawText(text, in: caption, font: font, color: captionColor, alignment: .center)
        }
    }

    private func drawTank(_ label: String, in rect: NSRect, fraction: Double, color: NSColor, stroke: NSColor,
                          scale s: CGFloat, palette: DocksidePalette, surface: (NSRect) -> Void) {
        let shell = NSBezierPath(roundedRect: rect, xRadius: 5 * s, yRadius: 5 * s)
        shell.lineWidth = 1.5 * s
        stroke.setStroke()
        shell.stroke()

        let interior = rect.insetBy(dx: 2.2 * s, dy: 2.2 * s)
        let liquid = NSRect(x: interior.minX, y: interior.minY, width: interior.width, height: interior.height * fraction)
        let text = NSRect(x: rect.minX, y: 33.5 * s, width: rect.width, height: 10.5 * s)
        let font = meterFont(8.5 * s, .bold)
        if fraction > 0 {
            CockpitDraw.clipping(to: interior, radius: 2.8 * s) {
                color.setFill()
                liquid.fill()
                surface(liquid)
            }
        }
        if liquid.intersects(text) {
            let labelWidth = ceil(textSize(label, font: font).width)
            let pillWidth = min(interior.width - 1 * s, labelWidth + 6 * s)
            let pill = NSRect(x: rect.midX - pillWidth / 2, y: text.minY - 0.5 * s,
                              width: pillWidth, height: text.height + 0.5 * s)
            let backing = palette.dark
                ? NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.74)
                : NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 0.88)
            backing.setFill()
            NSBezierPath(roundedRect: pill, xRadius: 3 * s, yRadius: 3 * s).fill()
        }
        drawText(label, in: text, font: font, color: palette.primary, alignment: .center)
    }

    private func drawThermometer(in cell: NSRect, top: NSRect, band: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        if theme == .pixel {
            drawPixelTemperature(in: top, palette: palette)
        } else {
            let text = valueText(.temperature)
            drawText(text, in: top, font: fittedMeterFont(text, width: top.width, size: 14.5 * s, weight: .bold),
                     color: valueColor(.temperature, palette: palette), alignment: .center)
        }
        let color = accent(.temperature, palette: palette)
        CockpitDraw.fillBar(band, fraction: thermalFraction, radius: 3.5 * s, lit: color, ghost: palette.ghost(color))
        drawLabel(Metric.temperature.label, in: cell, scale: s, palette: palette)
    }

    private func drawVerticalMeters(_ palette: DocksidePalette) {
        for metric in metrics {
            let cell = cell(metric)
            guard needsToDraw(cell) else { continue }
            let fullLabels = stage == .pinchedPlus
            let label: String
            if metric == .temperature, fullLabels { label = temperatureUnit.suffix }
            else if metric == .ram, fullLabels,
                    textSize(memory.stageLabel, font: meterFont(7, .medium)).width <= cell.width - 1 {
                label = memory.stageLabel
            }
            else { label = fullLabels ? metric.label : String(metric.label.prefix(1)) }
            let labelColor = metric == .ram ? palette.legible(palette.memory(memory.stage)) : palette.secondary
            let font = fittedMeterFont(label, width: cell.width - 1, size: fullLabels ? 8 : 7, weight: .medium)
            drawText(label, in: NSRect(x: cell.minX, y: cell.maxY - 17, width: cell.width, height: 11),
                     font: font, color: labelColor, alignment: .center)
            drawRail(metric, in: NSRect(x: cell.midX - 1.5, y: 8, width: 3, height: max(0, cell.height - 26)),
                     palette: palette, vertical: true)
        }
    }

    /// The pinched and micro rails: the same cockpit colors as the full cells, in one line.
    private func drawRail(_ metric: Metric, in rect: NSRect, palette: DocksidePalette, vertical: Bool = false) {
        func segment(_ start: Double, _ end: Double, thickness: CGFloat) -> NSRect {
            if vertical {
                return NSRect(x: rect.midX - thickness / 2, y: rect.minY + rect.height * start,
                              width: thickness, height: rect.height * (end - start))
            }
            return NSRect(x: rect.minX + rect.width * start, y: rect.midY - thickness / 2,
                          width: rect.width * (end - start), height: thickness)
        }
        let thickness = vertical ? rect.width : rect.height
        let color = accent(metric, palette: palette)
        palette.ghost(color).setFill()
        segment(0, 1, thickness: thickness).fill()

        let end = metric == .temperature ? thermalFraction : fraction(metric)
        color.setFill()
        segment(0, end, thickness: thickness).fill()
        if let phase = cometPhase(metric), end > 0 {
            let head = phase * 1.22
            let from = max(0, head - 0.22)
            let to = min(end, head)
            if to > from {
                Self.cometGradient?.draw(in: segment(from, to, thickness: thickness), angle: vertical ? -90 : 180)
            }
        }
    }

    private func cometPhase(_ metric: Metric, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard animationTimer?.timeInterval == Self.cometInterval, let start = pinnedSince[metric] else { return nil }
        let elapsed = now - (start + Self.engageAfter)
        guard elapsed >= 0 else { return nil }
        return (elapsed / Self.cometLap).truncatingRemainder(dividingBy: 1)
    }

    private func drawPixelTemperature(in rect: NSRect, palette: DocksidePalette) {
        let celsius = reading?.temperatureCelsius
        let digits = celsius.map { String(Int(temperatureUnit.displayDegrees($0).rounded())) } ?? "--"
        let suffix = temperatureUnit.suffix
        let suffixFont = meterFont(rect.height * (9.5 / 16.5), .bold)
        let suffixWidth = ceil(textSize(suffix, font: suffixFont).width)
        let units = CGFloat(digits.count) * 6.4 + CGFloat(max(0, digits.count - 1)) * 0.8
        let dot = max(0.35, min(rect.height / 9.1, (rect.width - suffixWidth - 2) / units))
        let pitch = dot * 1.35
        let gridHeight = dot * 9.1
        var x = rect.midX - (dot * units + suffixWidth + 2) / 2
        let y = rect.midY - gridHeight / 2
        let color = celsius == nil ? palette.tertiary : palette.legible(accent(.temperature, palette: palette))
        color.setFill()
        for character in digits {
            for (row, bits) in (Self.dotGlyphs[character] ?? []).enumerated() {
                for column in 0..<5 where bits & (1 << (4 - column)) != 0 {
                    NSRect(x: x + CGFloat(column) * pitch, y: y + CGFloat(6 - row) * pitch,
                           width: dot, height: dot).fill()
                }
            }
            x += dot * 7.2
        }
        drawText(suffix, in: NSRect(x: x, y: rect.midY + gridHeight / 2 - fontHeight(suffixFont),
                                    width: suffixWidth + 1, height: fontHeight(suffixFont)),
                 font: suffixFont, color: color)
    }

    private func meterFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        .monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    override func mouseEntered(with event: NSEvent) {
        closeTimer?.invalidate()
        beginHover()
    }

    override func mouseExited(with event: NSEvent) {
        guard hoverPanel.isVisible else { return dismissHover() }
        scheduleHoverClose()
    }

    func beginHover() {
        guard hoverTimer == nil, !hoverPanel.isVisible, !metrics.isEmpty, stage != .hidden else { return }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: stage.hoverDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverTimer = nil
                self.topAppsTimer?.invalidate()
                self.topAppsTimer = nil
                guard self.availableForEffects else { return }
                self.refreshHover()
                guard self.hoverPanel.isVisible else { return }
                self.loadTopApps()
                self.topAppsTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.loadTopApps() }
                }
            }
        }
    }

    private func loadTopApps() {
        let generation = hoverGeneration
        for metric in metrics where metric == .cpu || metric == .ram {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let rows: [StatsOverlayView.AppRow]
                if metric == .cpu {
                    rows = (TopProcesses.topCPUApps(limit: 5) ?? []).map {
                        StatsOverlayView.AppRow(name: $0.name, value: $0.percent, text: "\(Int($0.percent.rounded()))%")
                    }
                } else {
                    rows = (TopProcesses.topMemoryApps(limit: 5) ?? []).map {
                        StatsOverlayView.AppRow(name: $0.name, value: Double($0.bytes), text: Self.gigabytes($0.bytes))
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hoverGeneration == generation, self.availableForEffects else { return }
                    self.topAppRows[metric] = rows
                    self.refreshHover()
                }
            }
        }
    }

    private func refreshHover() {
        guard let window, let location, availableForEffects else { return }
        let anchor = window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.maxY), to: nil))
        let now = reading?.sampledAt ?? Date()
        let samples = history.samples(at: now)
        var tiles: [StatsOverlayView.Tile] = []
        var leaders: [(String, String)] = []
        var detail = StatsOverlayView.Detail()
        let physicalGB = Double(reading?.physicalMemoryBytes ?? 0) / 1_073_741_824
        for metric in metrics {
            let graph: [MinuteSamples<Double?>.Sample] = samples.map {
                MinuteSamples<Double?>.Sample(at: $0.at, value: value(metric, in: $0.value))
            }
            let peak = graph.compactMap(\.value).max()
            let live = formatted(value(metric), for: metric)
            let detailText: String?
            if metric == .ram {
                if let swap = reading?.swapUsedBytes {
                    let state = memory.isWriting ? "writing" : "idle"
                    detailText = "Swap \(Self.gigabytes(swap)) · \(state)"
                } else {
                    detailText = "Swap unavailable"
                }
            } else {
                detailText = nil
            }
            let range = metric == .temperature ? Self.thermalFloor...SystemStatsTemperature.fullScale : 0...100
            let unit = temperatureUnit
            let format: (Double) -> String
            let axis: (Double) -> String
            switch metric {
            case .temperature:
                format = { unit.formatted($0) }
                axis = { unit.label($0) }
            case .ram:
                format = { String(format: "%.1f GB", $0 / 100 * physicalGB) }
                axis = { String(format: "%.0f GB", $0 / 100 * physicalGB) }
            case .cpu, .gpu:
                format = { "\(Int($0.rounded()))%" }
                axis = { "\(Int($0.rounded()))%" }
            }
            let latest = graph.last(where: { $0.value != nil })?.value
            let current = value(metric)
            let zoomLive = metric == .ram && physicalGB > 0 ? current.map(format) ?? live : live
            func accentColor(_ palette: DocksidePalette) -> NSColor {
                metric == .temperature ? latest.map(palette.thermal) ?? accent(metric, palette: palette) : accent(metric, palette: palette)
            }
            let lightColor = accentColor(DocksidePalette(dark: false)), darkColor = accentColor(DocksidePalette(dark: true))
            tiles.append(StatsOverlayView.Tile(metric: metric, title: metric == .temperature ? "Temperature" : metric.label,
                                               live: live, zoomLive: zoomLive, liveValue: current, peak: formatted(peak, for: metric),
                                               detail: detailText, samples: graph, range: range, color: { $0.dark ? darkColor : lightColor },
                                               format: format, axis: axis))
            switch metric {
            case .cpu:
                let rows = topAppRows[metric]
                detail.cpuApps = rows ?? []
                leaders.append(("Top CPU", rows.map { $0.first.map { "\($0.name) (\($0.text))" } ?? "Unavailable" } ?? "Loading…"))
            case .gpu:
                let apps = reading?.topGPUApps ?? []
                detail.gpuApps = apps.map {
                    StatsOverlayView.AppRow(name: $0.name, value: $0.percent, text: "\(Int($0.percent.rounded()))%")
                }
                let topGPU = reading?.topGPUApp.map { "\($0.name) (\(Int($0.percent.rounded()))%)" } ?? "Unavailable"
                leaders.append(("Top GPU", topGPU))
            case .ram:
                let rows = topAppRows[metric]
                detail.ramApps = rows ?? []
                leaders.append(("Top RAM", rows.map { $0.first.map { "\($0.name) (\($0.text))" } ?? "Unavailable" } ?? "Loading…"))
                // A failed memory sample leaves the split unavailable instead of reporting every byte free.
                if let reading, reading.physicalMemoryBytes > 0, let percent = reading.memoryPercent, percent.isFinite {
                    let used = UInt64(min(100, max(0, percent)) / 100 * Double(reading.physicalMemoryBytes))
                    let compressed = min(used, reading.compressedBytes ?? 0)
                    detail.memory = StatsOverlayView.MemorySplit(
                        stage: memory.stageLabel, physical: reading.physicalMemoryBytes, appWired: used - compressed,
                        compressed: compressed, free: reading.physicalMemoryBytes - min(reading.physicalMemoryBytes, used),
                        swap: reading.swapUsedBytes, swapState: reading.swapUsedBytes == nil ? nil
                            : memory.isWriting ? "writing" : "idle")
                }
            case .temperature:
                detail.thermalCelsius = value(.temperature)
            }
        }
        hoverPanel.show(tiles: tiles, apps: leaders, detail: detail, now: now, at: anchor, location: location)
    }

    nonisolated private static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }

    private func formatted(_ value: Double?, for metric: Metric) -> String {
        if metric == .temperature { return temperatureUnit.formatted(value) }
        return value.map { "\(Int($0.rounded()))%" } ?? "—"
    }

    private func updateAccessibilityValue() {
        let descriptions = metrics.map { metric in
            switch metric {
            case .cpu, .gpu:
                let text = value(metric).map { "\(Int($0.rounded())) percent" } ?? "unavailable"
                return "\(metric.label) \(text)"
            case .ram:
                let used = memory.percent.map { "\(Int($0.rounded())) percent physical memory" } ?? "unavailable"
                return "RAM \(used), \(memory.stageLabel), SSD \(memory.ssdCaption)"
            case .temperature:
                let temp = value(metric).map {
                    "\(Int(temperatureUnit.displayDegrees($0).rounded())) \(temperatureUnit.spokenUnit)"
                } ?? "unavailable"
                return "Average CPU temperature \(temp)"
            }
        }
        setAccessibilityValue(descriptions.joined(separator: ", "))
    }
    private static let dotGlyphs: [Character: [UInt8]] = [
        "0": [0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110],
        "1": [0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110],
        "2": [0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111],
        "3": [0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110],
        "4": [0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010],
        "5": [0b11111, 0b10000, 0b10000, 0b11110, 0b00001, 0b00001, 0b11110],
        "6": [0b01110, 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110],
        "7": [0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000],
        "8": [0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110],
        "9": [0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00001, 0b01110],
        "-": [0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000]
    ]
}
