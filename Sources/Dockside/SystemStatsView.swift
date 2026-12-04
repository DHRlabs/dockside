import AppKit

@MainActor
final class SystemStatsView: NSView {
    enum Metric: Int, CaseIterable {
        case cpu, gpu, ram, temperature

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
    private var cpuHistory: [(at: Date, value: Double)] = []
    private var gpuHistory: [(at: Date, value: Double)] = []
    private var swapHistory: [(at: Date, rate: Double?)] = []
    private let hoverPanel = MeterHoverPanel()
    private var hoveredMeter: Metric?
    private var hoverGeneration = 0
    private var hoverTimer: Timer?
    private var topApp: String?
    private var occlusionObserver: NSObjectProtocol?
    private var displayOptionsObserver: NSObjectProtocol?

    private static let engageAfter = 15.0
    private static let fullHeatAfter = 180.0
    private static let normalCells: [CGFloat] = [58, 58, 122, 56]
    private static let compactCells: [CGFloat] = [45, 45, 105, 45]
    private static let archTicks = 15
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
                                       options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.visibilityChanged() }
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let displayOptionsObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver) }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }

    func width(for height: CGFloat, compact: Bool) -> CGFloat {
        height * (compact ? 5.80 : 7.44)
    }

    func update(_ reading: SystemStatsReading) {
        self.reading = reading
        let now = ProcessInfo.processInfo.systemUptime
        for metric in [Metric.cpu, .gpu] {
            if (value(metric) ?? 0) < 99.5 {
                pinnedSince[metric] = nil
            } else if pinnedSince[metric] == nil {
                pinnedSince[metric] = now
            }
        }
        let at = reading.sampledAt
        if let last = swapHistory.last, at < last.at { clearHistory() }
        if let cpu = reading.cpuPercent { cpuHistory.append((at, cpu)) }
        if let gpu = reading.gpuPercent { gpuHistory.append((at, gpu)) }
        let cutoff = at.addingTimeInterval(-60)
        cpuHistory.removeAll { $0.at < cutoff }
        gpuHistory.removeAll { $0.at < cutoff }
        if let last = swapHistory.last, at.timeIntervalSince(last.at) > 30 { sustainedThrashCount = 0 }
        if !memory.isThrashingSample {
            sustainedThrashCount = 0
        } else if swapHistory.last?.at != at {
            sustainedThrashCount = min(3, sustainedThrashCount + 1)
        }
        swapHistory.append((at, reading.swapWriteBytesPerSec))
        swapHistory.removeAll { $0.at < cutoff }
        updateAccessibilityValue()
        visibilityChanged()
        if hoverPanel.isVisible { refreshHover() }
    }

    func peakPercent(for metric: Metric) -> Double? {
        switch metric {
        case .cpu: cpuHistory.map(\.value).max()
        case .gpu: gpuHistory.map(\.value).max()
        case .ram, .temperature: nil
        }
    }

    private func clearHistory() {
        cpuHistory.removeAll()
        gpuHistory.removeAll()
        swapHistory.removeAll()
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
            if hoverPanel.isVisible { refreshHover() }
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

    func dismissHover() {
        hoverGeneration += 1
        hoverTimer?.invalidate()
        hoverTimer = nil
        hoveredMeter = nil
        topApp = nil
        hoverPanel.orderOut(nil)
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
        let now = ProcessInfo.processInfo.systemUptime
        let allowsMotion = visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let deadlines = allowsMotion ? pinnedSince.values.map { $0 + Self.engageAfter } : []
        scheduleEngagement(at: deadlines.filter { $0 > now }.min(), now: now)
        if allowsMotion, stage.rawValue >= DockStage.compact.rawValue, memory.isWriting {
            if swapStartedAt == nil { swapStartedAt = now }
        } else {
            swapStartedAt = nil
        }
        let active = swapStartedAt != nil || deadlines.contains { $0 <= now }
        if active && animationTimer == nil {
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshAnimation() }
            }
            animationTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !active {
            animationTimer?.invalidate()
            animationTimer = nil
        }
        needsDisplay = true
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

    private func heat(_ metric: Metric, now: TimeInterval) -> Double? {
        guard let start = pinnedSince[metric] else { return nil }
        let elapsed = now - (start + Self.engageAfter)
        return elapsed >= 0 ? min(1, elapsed / Self.fullHeatAfter) : nil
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
        for metric in pinnedSince.keys where heat(metric, now: now) != nil {
            setNeedsDisplay(cell(metric))
        }
        if swapStartedAt != nil { setNeedsDisplay(cell(.ram)) }
    }

    private func value(_ metric: Metric) -> Double? {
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

    /// CPU and GPU warm toward red when pinned. RAM and TEMP use telemetry colors.
    private func accent(_ metric: Metric, palette: DocksidePalette) -> NSColor {
        switch metric {
        case .ram: return palette.memory(memory.stage)
        case .temperature:
            return palette.thermal(value(metric) ?? 62.5)
        case .cpu, .gpu:
            let base = metric == .cpu ? palette.cpu : palette.gpu
            guard let heat = heat(metric, now: ProcessInfo.processInfo.systemUptime) else { return base }
            return DocksidePalette.ramp([base, palette.memory(.full), palette.memory(.spilling), palette.memory(.flooded)],
                                        at: max(0.2, heat))
        }
    }

    private func valueColor(_ metric: Metric, palette: DocksidePalette) -> NSColor {
        value(metric) == nil ? palette.tertiary : palette.primary
    }

    private func cell(_ metric: Metric) -> NSRect {
        let index = metric.rawValue
        if stage.rawValue >= DockStage.compact.rawValue {
            let compact = stage == .compact
            let widths = compact ? Self.compactCells : Self.normalCells
            let pad: CGFloat = compact ? 10 : 12
            let gutter: CGFloat = compact ? 10 : 18
            let scale = bounds.width / (compact ? 290 : 372)
            let x = pad + CGFloat(index) * gutter + widths.prefix(index).reduce(0, +)
            return NSRect(x: x * scale, y: 0, width: widths[index] * scale, height: bounds.height)
        }
        let width = bounds.width / 4
        return NSRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let palette = docksidePalette
        if stage == .micro {
            for metric in Metric.allCases {
                let y = bounds.midY + (1.5 - CGFloat(metric.rawValue)) * min(7, bounds.height / 6)
                drawRail(metric, in: NSRect(x: bounds.midX - 6, y: y - 1, width: 12, height: 2), palette: palette)
            }
        } else if stage.rawValue < DockStage.compact.rawValue {
            drawVerticalMeters(palette)
        } else {
            let s = min(1.25, max(0.9, bounds.height / 50))
            for (left, right) in zip(Metric.allCases, Metric.allCases.dropFirst()) {
                let center = (cell(left).maxX + cell(right).minX) / 2
                CockpitDraw.divider(at: center, height: bounds.height, scale: s, color: palette.border)
            }
            for metric in Metric.allCases where needsToDraw(cell(metric)) {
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
        let peak = peakPercent(for: metric).flatMap { peak in
            value(metric).flatMap { peak >= $0 + 3 ? peak / 100 : nil }
        }
        if theme == .material {
            drawUtilization(metric, in: top, scale: s, palette: palette)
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
            if let head = cometHead(metric), fraction > 0 {
                let from = max(0, head - 0.22), to = min(fraction, head)
                if to > from {
                    Self.cometGradient?.draw(in: NSRect(x: rail.minX + rail.width * from, y: rail.minY,
                                                       width: rail.width * (to - from), height: rail.height), angle: 180)
                }
            }
        } else {
            let center = CGPoint(x: cell.midX, y: 16.5 * s)
            let outer = min((cell.width - 4) / 2, 26.5 * s,
                            cell.maxY - center.y - 2.2 * s - 1)
            let thickness = (theme == .glass ? 7.5 : 8.5) * min(s, outer / 26.5)
            drawArch(center: center, outer: outer, thickness: thickness, fraction: fraction, peak: peak,
                     metric: metric, scale: s, color: color, palette: palette)
            // Allow for the narrower chord at the top of the digits and for pixel-block corners.
            let inner = max(0, outer - thickness - (theme == .pixel ? 0.5 * s : 0))
            let dy = min(10 * s, inner * 0.55)
            let chord = max(8, 2 * sqrt(inner * inner - dy * dy) - 0.5)
            let text = NSRect(x: cell.midX - chord / 2, y: 15 * s, width: chord, height: 15.5 * s)
            drawUtilization(metric, in: text, scale: s, palette: palette)
        }
        drawLabel(metric.label, in: cell, scale: s, palette: palette)
    }

    private func drawUtilization(_ metric: Metric, in rect: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        guard let value = value(metric) else {
            drawText("--", in: rect, font: meterFont(13.5 * s, .bold),
                     color: palette.tertiary, alignment: .center)
            return
        }
        let digits = String(Int(value.rounded()))
        let suffix = meterFont(8.5 * s, .semibold)
        let suffixWidth = ceil(textSize("%", font: suffix).width)
        let font = fittedMeterFont(digits, width: max(5, rect.width - suffixWidth), size: 13.5 * s, weight: .bold)
        let digitsWidth = ceil(textSize(digits, font: font).width)
        let x = rect.midX - (digitsWidth + suffixWidth) / 2
        drawText(digits, in: NSRect(x: x, y: rect.minY, width: digitsWidth, height: rect.height),
                 font: font, color: palette.primary)
        drawText("%", in: NSRect(x: x + digitsWidth, y: rect.minY, width: suffixWidth,
                                 height: rect.height - (font.ascender - suffix.ascender)),
                 font: suffix, color: palette.secondary)
    }

    private func drawArch(center: CGPoint, outer: CGFloat, thickness: CGFloat, fraction: Double, peak: Double?,
                          metric: Metric, scale s: CGFloat, color: NSColor, palette: DocksidePalette) {
        guard outer > 0 else { return }
        let count = Self.archTicks
        let ghost = palette.ghost(color)
        let head = cometHead(metric)
        func point(_ position: Double, radius: CGFloat) -> CGPoint {
            let angle = .pi * (1 - position)
            return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
        }
        func lit(_ index: Int) -> NSColor {
            let position = (Double(index) + 0.5) / Double(count)
            var tint = color
            // The leading lit tick is a luminous needle tip.
            if CockpitDraw.litAlpha(index: index + 1, count: count, fraction: fraction) == 0 {
                tint = DocksidePalette.mix(tint, .white, 0.35)
            }
            if let head, position <= head, head - position < 0.2 {
                tint = DocksidePalette.mix(tint, .white, (1 - (head - position) / 0.2) * 0.8)
            }
            return tint
        }
        func arc(_ from: Double, _ to: Double, radius: CGFloat, width: CGFloat, color: NSColor) {
            guard to > from else { return }
            let path = NSBezierPath()
            path.appendArc(withCenter: center, radius: radius,
                           startAngle: 180 * (1 - from), endAngle: 180 * (1 - to), clockwise: true)
            path.lineWidth = width
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
        }
        switch theme {
        case .glass:
            let radius = outer - thickness / 2
            arc(0, 1, radius: radius, width: thickness, color: ghost)
            arc(0, fraction, radius: radius, width: thickness, color: color)
            if let head {
                for slice in 0..<6 {
                    let start = max(0, head - Double(6 - slice) * 0.035)
                    let end = min(fraction, head - Double(5 - slice) * 0.035)
                    arc(start, end, radius: radius, width: thickness,
                        color: DocksidePalette.mix(color, .white, Double(slice + 1) * 0.12))
                }
            }
        case .pixel:
            let size = thickness * 0.4
            for index in 0..<count {
                let position = (Double(index) + 0.5) / Double(count)
                let alpha = CockpitDraw.litAlpha(index: index, count: count, fraction: fraction)
                for row in 0..<2 {
                    let radius = outer - size * (0.65 + 1.25 * CGFloat(row))
                    let p = point(position, radius: radius)
                    let dot = NSRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
                    ghost.setFill()
                    dot.fill()
                    if alpha > 0 {
                        lit(index).withAlphaComponent(alpha).setFill()
                        dot.fill()
                    }
                }
            }
        case .ticks, .material:
            let width = 3.1 * s
            for index in 0..<count {
                let position = (Double(index) + 0.5) / Double(count)
                CockpitDraw.roundTick(from: point(position, radius: outer - thickness), to: point(position, radius: outer),
                                      width: width, color: ghost)
                let alpha = CockpitDraw.litAlpha(index: index, count: count, fraction: fraction)
                if alpha > 0 {
                    CockpitDraw.roundTick(from: point(position, radius: outer - thickness),
                                          to: point(position, radius: outer),
                                          width: width, color: lit(index).withAlphaComponent(alpha))
                }
            }
        }

        if let peak {
            arc(fraction, peak, radius: outer + s, width: 1.5 * s, color: color.withAlphaComponent(0.4))
            CockpitDraw.roundTick(from: point(peak, radius: outer - 2.5 * s),
                                  to: point(peak, radius: outer + 2.2 * s), width: 2.2 * s, color: palette.primary)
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
        for metric in Metric.allCases {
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
        if let head = cometHead(metric), end > 0 {
            let from = max(0, head - 0.22)
            let to = min(end, head)
            if to > from {
                Self.cometGradient?.draw(in: segment(from, to, thickness: thickness), angle: vertical ? -90 : 180)
            }
        }
    }

    private func cometHead(_ metric: Metric) -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        guard animationTimer != nil, let start = pinnedSince[metric], let heat = heat(metric, now: now) else { return nil }
        let elapsed = now - (start + Self.engageAfter)
        let phase = (elapsed / (2 - heat * 1.3)).truncatingRemainder(dividingBy: 1)
        return phase < 0.7 ? phase / 0.7 * 1.22 : nil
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

    override func mouseEntered(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { dismissHover() }

    private func hover(at point: CGPoint) {
        guard bounds.contains(point), stage != .hidden else { dismissHover(); return }
        let metric = stage == .micro ? Metric.ram : Metric.allCases.first { cell($0).contains(point) }
        guard let metric, metric != hoveredMeter else { return }
        dismissHover()
        hoveredMeter = metric
        hoverTimer = Timer.scheduledTimer(withTimeInterval: stage.hoverDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showHover(metric) }
        }
    }

    private func showHover(_ metric: Metric) {
        guard availableForEffects, hoveredMeter == metric else { return }
        refreshHover()
        guard stage != .micro, metric == .cpu || metric == .ram else { return }
        let generation = hoverGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let text: String
            if metric == .cpu {
                text = TopProcesses.topCPU().map { "\($0.name) (\(Int($0.percent.rounded()))%)" } ?? "Unavailable"
            } else {
                text = TopProcesses.topMemory().map { "\($0.name) (\(Self.bytes($0.bytes)))" } ?? "Unavailable"
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.hoverGeneration == generation, self.availableForEffects else { return }
                self.topApp = text
                self.refreshHover()
            }
        }
    }

    private func refreshHover() {
        guard let metric = hoveredMeter, let window, let location, availableForEffects else { return }
        let center = stage == .micro ? bounds.midX : cell(metric).midX
        let anchor = window.convertPoint(toScreen: convert(NSPoint(x: center, y: bounds.maxY), to: nil))
        let title: String
        let badge: (String, MemoryTankStage)?
        let rows: [(String, String)]
        let chart: MeterHoverPanel.Chart?
        if stage == .micro {
            title = "SYSTEM"
            badge = nil
            chart = nil
            rows = Metric.allCases.map { metric in
                (metric == .ram ? memory.stageLabel : metric.label, valueText(metric))
            } + [("CPU 1m peak", peakText(.cpu)), ("GPU 1m peak", peakText(.gpu))]
        } else {
            switch metric {
            case .ram:
                title = "MEMORY"
                badge = memory.stage.map { ($0.label, $0) }
                chart = .memory(memory, swapHistory)
                rows = [
                    ("App + Wired", Self.bytes(memory.appAndWired)),
                    ("Compressed", Self.bytes(reading?.compressedBytes)),
                    ("Free / Available", Self.bytes(memory.headroom)),
                    ("Physical used / total", "\(Self.bytes(reading?.memoryUsedBytes)) / \(Self.bytes(reading?.physicalMemoryBytes))"),
                    ("Swap on disk", Self.bytes(reading?.swapUsedBytes)),
                    ("Swap write", Self.rate(reading?.swapWriteBytesPerSec)),
                    ("Swap written since boot", Self.bytes(reading?.swapWrittenSinceBootBytes)),
                    ("Swap read", Self.rate(reading?.swapReadBytesPerSec)),
                    ("Decompression", Self.rate(reading?.decompressionBytesPerSec)),
                    ("Kernel pressure", (reading?.memoryPressureLevel ?? .unknown).rawValue.capitalized),
                    ("Top RAM app", topApp ?? "Loading…")
                ]
            case .temperature:
                title = "TEMPERATURE"
                badge = nil
                chart = nil
                let temp = reading?.temperatureCelsius
                let c = ("Celsius", temp.map { String(format: "%.2f°C", $0) } ?? "Unavailable")
                let f = ("Fahrenheit", temp.map { String(format: "%.2f°F", TemperatureUnit.fahrenheit.displayDegrees($0)) } ?? "Unavailable")
                rows = (temperatureUnit == .fahrenheit ? [f, c] : [c, f])
                    + [("CPU sensors", reading?.temperatureSensorCount.map(String.init) ?? "Unavailable")]
            case .cpu, .gpu:
                title = metric.label
                badge = nil
                chart = nil
                let app = metric == .cpu ? topApp ?? "Loading…" : reading?.topGPUApp.map {
                    "\($0.name) (\(Int($0.percent.rounded()))%)"
                } ?? "Unavailable"
                rows = [("Utilization", valueText(metric)), ("1m peak", peakText(metric)), ("Top app", app)]
            }
        }
        hoverPanel.show(title: title, badge: badge, rows: rows, chart: chart,
                        at: anchor, location: location)
    }

    private func peakText(_ metric: Metric) -> String {
        peakPercent(for: metric).map { "\(Int($0.rounded()))%" } ?? "Unavailable"
    }

    nonisolated private static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f GB", Double(value) / 1_073_741_824)
    }

    private static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        let rate = value / 1_000_000
        if rate > 0, rate < 0.001 { return "<0.001 MB/s" }
        return String(format: rate < 1 ? "%.3f MB/s" : "%.1f MB/s", rate)
    }

    private func updateAccessibilityValue() {
        func utilization(_ metric: Metric) -> String {
            value(metric).map { "\(Int($0.rounded())) percent" } ?? "unavailable"
        }
        let temp = reading?.temperatureCelsius.map {
            "\(Int(temperatureUnit.displayDegrees($0).rounded())) \(temperatureUnit.spokenUnit)"
        } ?? "unavailable"
        let m = memory
        let used = m.percent.map { "\(Int($0.rounded())) percent physical memory" } ?? "unavailable"
        let ram = m.stage == nil ? used : "\(used), \(m.stageLabel), SSD \(m.ssdCaption)"
        setAccessibilityValue("CPU \(utilization(.cpu)), GPU \(utilization(.gpu)), RAM \(ram), average CPU temperature \(temp)")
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

@MainActor
private final class MeterHoverPanel: NSPanel {
    enum Chart {
        case memory(MemoryGauge, [(at: Date, rate: Double?)])
    }

    private let card = StatsHoverCard()
    private let backdrop: GlassBackdropView

    init() {
        backdrop = GlassBackdropView(contentView: card, cornerRadius: 12)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = backdrop
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        backdrop.setTheme(theme)
    }
    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    func show(title: String, badge: (String, MemoryTankStage)?, rows: [(String, String)], chart: Chart?,
              at point: CGPoint, location: DockLocation) {
        card.update(title: title, badge: badge, rows: rows, chart: chart)
        let width: CGFloat = chart == nil ? (title == "SYSTEM" ? 164 : 240) : 280
        let height = CGFloat(43 + rows.count * 19 + (chart == nil ? 0 : 75))
        let frame = location.hoverFrame(size: CGSize(width: width, height: height),
                                        x: point.x - width / 2, above: point.y)
        if self.frame != frame { setFrame(frame, display: true) }
        if !isVisible { orderFrontRegardless() }
    }
}

@MainActor
private final class StatsHoverCard: NSView {
    private var title = ""
    private var badge: (String, MemoryTankStage)?
    private var rows: [(String, String)] = []
    private var chart: MeterHoverPanel.Chart?

    func update(title: String, badge: (String, MemoryTankStage)?, rows: [(String, String)],
                chart: MeterHoverPanel.Chart?) {
        self.title = title
        self.badge = badge
        self.rows = rows
        self.chart = chart
        setAccessibilityElement(true)
        setAccessibilityLabel(title)
        setAccessibilityValue(rows.map { "\($0.0) \($0.1)" }.joined(separator: ", "))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = docksidePalette
        let width = bounds.width - 28
        var y = bounds.maxY - 28
        let headerFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        drawText(title, in: NSRect(x: 14, y: y, width: width, height: 15), font: headerFont, color: palette.primary)
        if let (label, tier) = badge {
            let color = palette.legible(palette.memory(tier))
            let badgeWidth = ceil(textSize(label, font: headerFont).width) + 12
            let box = NSRect(x: bounds.maxX - 14 - badgeWidth, y: y - 1, width: badgeWidth, height: 17)
            color.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            drawText(label, in: box.insetBy(dx: 3, dy: 1), font: headerFont, color: color, alignment: .center)
        }
        y -= 24
        if case .memory(let memory, let history) = chart {
            drawMemorySummary(memory, in: NSRect(x: 14, y: y + 6, width: width, height: 7), palette: palette)
            drawLegend(memory, in: NSRect(x: 14, y: y - 10, width: width, height: 13), palette: palette)
            y -= 25
            drawText("SWAP-OUT · 60S", in: NSRect(x: 14, y: y - 1, width: width, height: 12),
                     font: .monospacedDigitSystemFont(ofSize: 9, weight: .medium), color: palette.secondary)
            let stroke = memory.isWriting ? palette.memory(memory.stage) : palette.secondary
            drawSparkline(history, in: NSRect(x: 14, y: y - 26, width: width, height: 22), color: stroke, palette: palette)
            y -= 46
        }
        let rowFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        for (label, value) in rows {
            guard y >= 0 else { break }
            palette.border.setFill()
            NSRect(x: 14, y: y + 15, width: width, height: 0.5).fill()
            let labelWidth = min(ceil(textSize(label, font: rowFont).width) + 2, width * 0.56)
            drawText(label, in: NSRect(x: 14, y: y, width: labelWidth, height: 15),
                     font: rowFont, color: palette.secondary)
            drawText(value, in: NSRect(x: 19 + labelWidth, y: y, width: width - labelWidth - 5, height: 15),
                     font: valueFont, color: palette.primary, alignment: .right)
            y -= 19
        }
    }

    private func drawMemorySummary(_ memory: MemoryGauge, in rect: NSRect, palette: DocksidePalette) {
        let color = palette.memory(memory.stage)
        CockpitDraw.fillBar(rect, fraction: memory.usedFraction, radius: 2, lit: color, ghost: palette.ghost(color))
        let compressed = min(memory.usedFraction, memory.compressedFraction)
        palette.ramCompressed.setFill()
        NSRect(x: rect.minX + rect.width * (memory.usedFraction - compressed), y: rect.minY,
               width: rect.width * compressed, height: rect.height).fill()
    }

    private func drawLegend(_ memory: MemoryGauge, in rect: NSRect, palette: DocksidePalette) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        var x = rect.minX
        for (text, color) in [("App + Wired", palette.memory(memory.stage)), ("Compressed", palette.ramCompressed),
                              ("Free", palette.secondary)] {
            let width = ceil(textSize(text, font: font).width)
            drawText(text, in: NSRect(x: x, y: rect.minY, width: width + 1, height: rect.height),
                     font: font, color: palette.legible(color))
            x += width + 8
        }
    }

    private func drawSparkline(_ history: [(at: Date, rate: Double?)], in rect: NSRect,
                               color: NSColor, palette: DocksidePalette) {
        palette.track.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 0.5).fill()
        guard let last = history.last, history.contains(where: { $0.rate != nil }) else { return }
        let maxRate = max(1_000_000, history.compactMap(\.rate).max() ?? 0)
        let stroke = NSBezierPath()
        var previous: Date?
        for sample in history {
            guard let rate = sample.rate else { previous = nil; continue }
            let x = rect.maxX - rect.width * last.at.timeIntervalSince(sample.at) / 60
            let point = CGPoint(x: x, y: rect.minY + rect.height * rate / maxRate)
            if let previous, sample.at.timeIntervalSince(previous) < 5 { stroke.line(to: point) }
            else { stroke.move(to: point) }
            previous = sample.at
        }
        color.setStroke()
        stroke.lineWidth = 1.25
        stroke.stroke()
    }
}
