import AppKit

@MainActor
final class SystemStatsView: NSView {
    private enum Metric: Int, CaseIterable {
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
    /// CPU, GPU, RAM bay and TEMP, left to right, at the normal and compact stages.
    private static let cellEdges: [CGFloat] = [0, 0.208, 0.416, 0.775, 1.0]
    private static let archTicks = 20
    private static let thermalTicks = 15
    private static let thermalFloor = 25.0, thermalCeiling = 100.0
    private static let swapGradient = NSGradient(starting: NSColor.white.withAlphaComponent(0.75),
                                                  ending: NSColor.white.withAlphaComponent(0))
    private var memory: MemoryGauge { MemoryGauge(reading: reading) }
    private var hasActiveSwap: Bool { memory.activity != .cold && memory.swapEnd > MemoryGauge.wall }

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
        height * (compact ? 3.96 : 4.62)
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
        if let last = swapHistory.last, reading.sampledAt < last.at { swapHistory.removeAll() }
        swapHistory.append((reading.sampledAt, reading.swapWriteBytesPerSec))
        swapHistory.removeAll { reading.sampledAt.timeIntervalSince($0.at) > 60 }
        updateAccessibilityValue()
        visibilityChanged()
        if hoverPanel.isVisible { refreshHover() }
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
        if reset { pinnedSince.removeAll() }
        let visible = availableForEffects && !reset
        if !visible { dismissHover() }
        let now = ProcessInfo.processInfo.systemUptime
        let allowsMotion = visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let deadlines = allowsMotion ? pinnedSince.values.map { $0 + Self.engageAfter } : []
        scheduleEngagement(at: deadlines.filter { $0 > now }.min(), now: now)
        if allowsMotion && hasActiveSwap {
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

    private func swapPhase(_ activity: SwapActivity) -> Double? {
        guard let start = swapStartedAt, let cycle = activity.cycle else { return nil }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        return (elapsed / cycle).truncatingRemainder(dividingBy: 1)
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

    private func thermalGhost(_ index: Int, palette: DocksidePalette) -> NSColor {
        let span = Self.thermalCeiling - Self.thermalFloor
        let midpoint = (Double(index) + 0.5) / Double(Self.thermalTicks)
        return palette.ghost(palette.thermal(Self.thermalFloor + span * midpoint))
    }

    private func valueText(_ metric: Metric) -> String {
        switch metric {
        case .ram: memory.readout
        case .temperature: temperatureUnit.formatted(value(metric))
        case .cpu, .gpu: value(metric).map { "\(Int($0.rounded()))%" } ?? "--"
        }
    }

    /// The live accent of a metric: CPU and GPU cross-fade toward amber, orange and red once
    /// pinned, the temperature wears its thermal hue, and RAM its coral.
    private func accent(_ metric: Metric, palette: DocksidePalette) -> NSColor {
        switch metric {
        case .ram: return palette.ramPhysical
        case .temperature:
            guard let celsius = value(metric) else { return palette.tertiary }
            return palette.thermal(celsius)
        case .cpu, .gpu:
            let base = metric == .cpu ? palette.cpu : palette.gpu
            guard let heat = heat(metric, now: ProcessInfo.processInfo.systemUptime) else { return base }
            return DocksidePalette.ramp([base, palette.swap(.trickle), palette.swap(.scratching), palette.swap(.grinding)],
                                        at: max(0.2, heat))
        }
    }

    private func valueColor(_ metric: Metric, palette: DocksidePalette) -> NSColor {
        value(metric) == nil ? palette.tertiary : palette.primary
    }

    private func caption(_ metric: Metric) -> String {
        switch metric {
        case .cpu, .gpu: return ""
        case .temperature:
            return reading?.temperatureSensorCount.map { $0 == 1 ? "1 sensor" : "\($0) sensors" } ?? ""
        case .ram:
            let detail: String
            if memory.activity != .cold, let rate = reading?.swapWriteBytesPerSec {
                detail = Self.rate(rate)
            } else if memory.status != .normal, memory.activity == .cold, memory.heavilyCompressed {
                detail = String(format: "%.1fG comp", Double(memory.compressed) / 1_073_741_824)
            } else if memory.swap > 0, reading?.swapWriteBytesPerSec != nil {
                detail = MemoryGauge.shortGB(memory.swap) + " swap idle"
            } else if let headroom = memory.headroom {
                detail = MemoryGauge.shortGB(headroom) + " free"
            } else {
                detail = ""
            }
            return memory.status == .normal ? detail
                : [memory.status.label, detail].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private func cell(_ metric: Metric) -> NSRect {
        if stage.rawValue >= DockStage.compact.rawValue {
            let edges = Self.cellEdges
            let index = metric.rawValue
            return NSRect(x: bounds.width * edges[index], y: 0,
                          width: bounds.width * (edges[index + 1] - edges[index]), height: bounds.height)
        }
        let width = bounds.width / 4
        return NSRect(x: CGFloat(metric.rawValue) * width, y: 0, width: width, height: bounds.height)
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
            for metric in Metric.allCases where needsToDraw(cell(metric)) {
                drawCockpit(metric, palette: palette)
            }
        }
    }

    // MARK: Cockpit cells

    /// Three disjoint vertical bands per cell, scaled from the 50-point Dock:
    /// readout 29.5-44, instrument 19.5-27.5 (wall 17.5-29.5), label 6.5-16.5.
    private func drawCockpit(_ metric: Metric, palette: DocksidePalette) {
        let cell = cell(metric)
        let s = min(1.25, max(0.9, cell.height / 50))
        switch metric {
        case .cpu, .gpu: drawGauge(metric, in: cell, scale: s, palette: palette)
        case .ram: drawMemoryBay(in: cell, scale: s, palette: palette)
        case .temperature: drawThermometer(in: cell, scale: s, palette: palette)
        }
        if theme == .material, metric != .cpu {
            palette.border.setFill()
            NSRect(x: cell.minX, y: 10, width: 0.5, height: max(0, cell.height - 20)).fill()
        }
    }

    private func drawLabel(_ text: String, in cell: NSRect, scale s: CGFloat, color: NSColor,
                           alignment: NSTextAlignment, x: CGFloat? = nil, width: CGFloat? = nil) {
        drawText(text, in: NSRect(x: x ?? cell.minX, y: 6.5 * s, width: width ?? cell.width, height: 10 * s),
                 font: meterFont(8 * s, .semibold), color: color, alignment: alignment)
    }

    // CPU and GPU: a 20-tick, 180-degree arch (a rail in the material theme).
    private func drawGauge(_ metric: Metric, in cell: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        let color = accent(metric, palette: palette)
        let fraction = fraction(metric)
        let known = value(metric) != nil
        let label = metric.label
        if theme == .material {
            let x = cell.minX + 4, w = cell.width - 8
            drawText(valueText(metric), in: NSRect(x: x, y: 29.5 * s, width: w, height: 14.5 * s),
                     font: fittedMeterFont("100%", width: w, size: 12 * s, weight: .semibold),
                     color: valueColor(metric, palette: palette), alignment: .center)
            let rail = NSRect(x: x, y: 19.5 * s, width: w, height: 8 * s)
            CockpitDraw.drawBar(in: rail, count: Self.archTicks, fraction: known ? fraction : 0, theme: .material,
                                lit: color, ghost: palette.ghost(color), scale: s)
            if let head = cometHead(metric), fraction > 0 {
                let from = max(0, head - 0.22), to = min(fraction, head)
                if to > from {
                    Self.swapGradient?.draw(in: NSRect(x: rail.minX + rail.width * from, y: rail.midY - 1.5,
                                                       width: rail.width * (to - from), height: 3), angle: 180)
                }
            }
        } else {
            let center = CGPoint(x: cell.midX, y: 0.40 * cell.height)
            let outer = min((cell.width - 6) / 2, 0.42 * cell.height)
            let thickness = outer * (4.5 / 21)
            drawArch(center: center, outer: outer, thickness: thickness, fraction: known ? fraction : 0,
                     metric: metric, color: color, palette: palette)
            // The value sits inside the inner chord, clear of the label below the arch's base.
            let inner = outer - thickness
            let dy = 29 * s - center.y
            let chord = max(8, 2 * sqrt(max(0, inner * inner - dy * dy)) - 1)
            drawText(valueText(metric), in: NSRect(x: cell.midX - chord / 2, y: 18.5 * s, width: chord, height: 12 * s),
                     font: fittedMeterFont("100%", width: chord, size: 10 * s, weight: .semibold),
                     color: valueColor(metric, palette: palette), alignment: .center)
        }
        drawLabel(label, in: cell, scale: s, color: palette.secondary, alignment: .center)
    }

    private func drawArch(center: CGPoint, outer: CGFloat, thickness: CGFloat, fraction: Double,
                          metric: Metric, color: NSColor, palette: DocksidePalette) {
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
        switch theme {
        case .glass:
            func arc(_ from: Double, _ to: Double, _ stroke: NSColor) {
                guard to > from else { return }
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: outer - thickness / 2,
                               startAngle: 180 * (1 - from), endAngle: 180 * (1 - to), clockwise: true)
                path.lineWidth = thickness * 0.9
                path.lineCapStyle = .round
                stroke.setStroke()
                path.stroke()
            }
            arc(0, 1, ghost)
            arc(0, fraction, color)
            if let head {
                for slice in 0..<6 {
                    let start = max(0, head - Double(6 - slice) * 0.035)
                    let end = min(fraction, head - Double(5 - slice) * 0.035)
                    arc(start, end, DocksidePalette.mix(color, .white, Double(slice + 1) * 0.12))
                }
            }
        case .pixel:
            let size = max(1.2, outer * 0.085)
            for index in 0..<count {
                let position = (Double(index) + 0.5) / Double(count)
                let alpha = CockpitDraw.litAlpha(index: index, count: count, fraction: fraction)
                for row in 0..<2 {
                    let radius = outer - size * (0.8 + 1.15 * CGFloat(row))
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
            let width = max(1.2, outer * 0.085)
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
    }

    // RAM: hero, swap rate, pipeline with wall, status pill and compressed size.
    private func drawMemoryBay(in cell: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        let m = memory
        let x0 = cell.minX + 4, width = cell.width - 8
        let writing = m.activity != .cold

        // Top row: hero on the left, swap rate or parked swap over the swap ticks on the right.
        let hero = m.readout
        let heroColor: NSColor
        if hero == "--" { heroColor = palette.tertiary }
        else if m.showsHeadroom { heroColor = palette.primary }
        else if m.showsOverflow { heroColor = writing ? palette.swap(m.activity) : palette.status(m.status) }
        else { heroColor = palette.ramPhysical }
        var right: (String, NSColor)?
        if let rate = m.swapRate {
            right = (Self.compactRate(rate), palette.swap(m.activity))
        } else if let parked = m.parkedSwap {
            right = (MemoryGauge.shortGB(parked), palette.swap(.cold))
        }
        let smallFont = meterFont(8 * s, .semibold)
        let gap: CGFloat = 3
        let rightWidth = right.map { ceil(textSize($0.0, font: smallFont).width) } ?? 0
        let freeWidth = m.showsHeadroom ? ceil(textSize("free", font: smallFont).width) : 0
        let reserved = (rightWidth > 0 ? rightWidth + gap : 0) + (freeWidth > 0 ? freeWidth + 2 : 0)
        let heroFont = fittedMeterFont(hero, width: max(8, width - reserved), size: 12 * s, weight: .semibold)
        let heroWidth = ceil(textSize(hero, font: heroFont).width)
        let topY = 29.5 * s, topHeight = 14.5 * s
        drawText(hero, in: NSRect(x: x0, y: topY, width: heroWidth + 1, height: topHeight),
                 font: heroFont, color: heroColor)
        let shift = heroFont.ascender - smallFont.ascender
        if m.showsHeadroom {
            drawText("free", in: NSRect(x: x0 + heroWidth + 2, y: topY - shift, width: freeWidth + 1, height: topHeight),
                     font: smallFont, color: palette.primary)
        }
        if let right {
            drawText(right.0, in: NSRect(x: x0 + width - rightWidth - 1, y: topY - shift, width: rightWidth + 1, height: topHeight),
                     font: smallFont, color: right.1, alignment: .right)
        }

        // Middle: the pipeline and its wall.
        let band = NSRect(x: x0, y: 19.5 * s, width: width, height: 8 * s)
        drawPipeline(in: band, scale: s, memory: m, palette: palette)
        let wallX = band.minX + band.width * MemoryGauge.wall
        palette.primary.setFill()
        NSRect(x: wallX - 0.75, y: 17.5 * s, width: 1.5, height: 12 * s).fill()

        // Bottom: calm "RAM" or a status pill, and the compressed size when it fits.
        var leftWidth: CGFloat
        if m.status == .normal {
            let label = Metric.ram.label
            leftWidth = ceil(textSize(label, font: smallFont).width)
            drawLabel(label, in: cell, scale: s, color: palette.secondary, alignment: .left, x: x0, width: leftWidth + 1)
        } else {
            let label = m.status.label
            let color = palette.status(m.status)
            leftWidth = ceil(textSize(label, font: smallFont).width) + 8
            let pill = NSRect(x: x0, y: 6.5 * s + 0.5, width: leftWidth, height: 10 * s - 1)
            color.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 3, yRadius: 3).fill()
            drawText(label, in: NSRect(x: pill.minX, y: 6.5 * s, width: pill.width, height: 10 * s),
                     font: smallFont, color: color, alignment: .center)
        }
        if m.showsCompressedSize {
            let text = MemoryGauge.shortGB(m.compressed) + " cmp"
            let font = meterFont(7.5 * s, .regular)
            let textWidth = ceil(textSize(text, font: font).width)
            if leftWidth + 4 + textWidth <= width {
                drawText(text, in: NSRect(x: x0 + width - textWidth - 1, y: 6.5 * s, width: textWidth + 1, height: 10 * s),
                         font: font, color: m.heavilyCompressed ? palette.ramCompressed : palette.secondary,
                         alignment: .right)
            }
        }
    }

    /// 18 physical slots (0-85% of RAM) and 6 swap slots either side of the wall at 72% of the width.
    private func drawPipeline(in band: NSRect, scale s: CGFloat, memory m: MemoryGauge, palette: DocksidePalette) {
        let wall = MemoryGauge.wall
        let physicalSlots = 18, swapSlots = 6
        let physicalWidth = band.width * wall
        let swapX = band.minX + physicalWidth
        let physicalPitch = physicalWidth / CGFloat(physicalSlots)
        let swapPitch = (band.width - physicalWidth) / CGFloat(swapSlots)
        let endSlots = m.physicalEnd / wall * Double(physicalSlots)
        let squeezeSlots = min(endSlots, m.squeezeStart / wall * Double(physicalSlots))
        let swapLit = min(1, max(0, (m.swapEnd - wall) / (1 - wall))) * Double(swapSlots)
        let coral = palette.ramPhysical, violet = palette.ramCompressed, indigo = palette.swap(.cold)
        let tier = palette.swap(m.activity)
        let phase = swapPhase(m.activity)
        let animating = phase != nil && swapLit > 0
        let position = phase ?? 0
        let pulse = animating && m.activity == .grinding
            ? CGFloat(0.82 + 0.18 * (0.5 + 0.5 * sin(2 * .pi * position))) : 1
        let chaser = position * (swapLit + 1.5) - 0.75

        func swapColor(_ index: Int) -> NSColor {
            guard animating else { return tier }
            let distance = abs(Double(index) + 0.5 - chaser)
            return DocksidePalette.mix(tier, .white, max(0, 1 - distance / 1.3) * 0.75)
        }

        switch theme {
        case .ticks, .pixel:
            func paint(_ slot: NSRect, color: NSColor, alpha: CGFloat, double: Bool) {
                guard alpha > 0 else { return }
                let paint = color.withAlphaComponent(color.alphaComponent * alpha)
                if theme == .pixel {
                    paint.setFill()
                    if double {
                        let half = max(0.4, (slot.width - 0.5) / 2)
                        NSRect(x: slot.minX, y: slot.minY, width: half, height: slot.height).fill()
                        NSRect(x: slot.maxX - half, y: slot.minY, width: half, height: slot.height).fill()
                    } else {
                        slot.fill()
                    }
                } else if double {
                    let thin = max(0.8, 0.9 * s)
                    for fractionX in [0.27, 0.73] {
                        let x = slot.minX + slot.width * CGFloat(fractionX)
                        CockpitDraw.roundTick(from: NSPoint(x: x, y: slot.minY), to: NSPoint(x: x, y: slot.maxY),
                                              width: thin, color: paint)
                    }
                } else {
                    let x = slot.midX
                    CockpitDraw.roundTick(from: NSPoint(x: x, y: slot.minY), to: NSPoint(x: x, y: slot.maxY),
                                          width: min(max(1, slot.width - 1.2), 1.7 * s), color: paint)
                }
            }
            func slotRect(_ x: CGFloat, _ pitch: CGFloat) -> NSRect {
                NSRect(x: x, y: band.minY, width: max(0.5, pitch - (theme == .pixel ? 0.8 : 0)), height: band.height)
            }
            for index in 0..<physicalSlots {
                let slot = slotRect(band.minX + CGFloat(index) * physicalPitch, physicalPitch)
                paint(slot, color: palette.ghost(coral), alpha: 1, double: false)
                let app = min(1, max(0, min(Double(index + 1), squeezeSlots) - Double(index)))
                let compressed = min(1, max(0, min(Double(index + 1), endSlots) - max(Double(index), squeezeSlots)))
                let covered = app + compressed
                guard covered > 0 else { continue }
                let alpha = CGFloat(covered >= 1 ? 1 : max(0.35, covered))
                paint(slot, color: compressed > app ? violet : coral, alpha: alpha, double: compressed > app)
            }
            for index in 0..<swapSlots {
                let slot = slotRect(swapX + CGFloat(index) * swapPitch, swapPitch)
                paint(slot, color: palette.ghost(indigo), alpha: 1, double: false)
                let alpha = CockpitDraw.litAlpha(index: index, count: swapSlots, fraction: swapLit / Double(swapSlots))
                paint(slot, color: m.activity == .cold ? indigo : swapColor(index), alpha: alpha * pulse, double: false)
            }
        case .glass, .material:
            let thickness = theme == .glass ? 6 * s : 4
            let rail = NSRect(x: band.minX, y: band.midY - thickness / 2, width: band.width, height: thickness)
            let physicalRect = NSRect(x: rail.minX, y: rail.minY, width: physicalWidth - 1.5, height: rail.height)
            let swapRect = NSRect(x: swapX + 1.5, y: rail.minY, width: rail.width - physicalWidth - 1.5, height: rail.height)
            func zone(_ rect: NSRect, _ body: () -> Void) {
                if theme == .glass { CockpitDraw.clipping(toCapsule: rect, body) } else { body() }
            }
            zone(physicalRect) {
                palette.ghost(coral).setFill()
                physicalRect.fill()
                let squeezeX = physicalRect.minX + physicalRect.width * CGFloat(squeezeSlots / Double(physicalSlots))
                let endX = physicalRect.minX + physicalRect.width * CGFloat(endSlots / Double(physicalSlots))
                coral.setFill()
                NSRect(x: physicalRect.minX, y: rail.minY, width: max(0, squeezeX - physicalRect.minX), height: rail.height).fill()
                // Compressed RAM is hatched: a 1-point stripe every 2 points reads as squeezed.
                violet.setFill()
                var stripe = squeezeX
                while stripe < endX {
                    NSRect(x: stripe, y: rail.minY, width: min(1, endX - stripe), height: rail.height).fill()
                    stripe += 2
                }
            }
            zone(swapRect) {
                palette.ghost(indigo).setFill()
                swapRect.fill()
                let fillEnd = swapRect.minX + swapRect.width * CGFloat(swapLit / Double(swapSlots))
                (m.activity == .cold ? indigo : tier).withAlphaComponent(pulse).setFill()
                NSRect(x: swapRect.minX, y: rail.minY, width: max(0, fillEnd - swapRect.minX), height: rail.height).fill()
                if animating {
                    let head = swapRect.minX + swapRect.width * CGFloat(max(0, min(swapLit, chaser + 0.75)) / Double(swapSlots))
                    NSColor.white.withAlphaComponent(0.6).setFill()
                    NSRect(x: max(swapRect.minX, head - 2), y: rail.minY, width: min(2, fillEnd - swapRect.minX), height: rail.height).fill()
                }
            }
        }
    }

    // TEMP: readout, 15-tick thermal bar from 25 to 100 degrees C, label.
    private func drawThermometer(in cell: NSRect, scale s: CGFloat, palette: DocksidePalette) {
        let x0 = cell.minX + 4, width = cell.width - 8
        let celsius = reading?.temperatureCelsius
        let thermal = celsius.map { palette.thermal($0) }
        let top = NSRect(x: x0, y: 29.5 * s, width: width, height: 14.5 * s)
        if theme == .pixel {
            drawPixelTemperature(in: top, palette: palette)
        } else {
            let reference = "100" + temperatureUnit.suffix
            drawText(valueText(.temperature), in: top,
                     font: fittedMeterFont(reference, width: width, size: 12 * s, weight: .semibold),
                     color: valueColor(.temperature, palette: palette))
        }

        let band = NSRect(x: x0, y: 19.5 * s, width: width, height: 8 * s)
        let count = Self.thermalTicks
        let fraction = thermalFraction
        let pitch = band.width / CGFloat(count)
        switch theme {
        case .ticks:
            for index in 0..<count {
                let x = band.minX + (CGFloat(index) + 0.5) * pitch
                let tick = min(max(1, pitch - 0.9), 1.7 * s)
                CockpitDraw.roundTick(from: NSPoint(x: x, y: band.minY), to: NSPoint(x: x, y: band.maxY),
                                      width: tick, color: thermalGhost(index, palette: palette))
                let alpha = CockpitDraw.litAlpha(index: index, count: count, fraction: fraction)
                if alpha > 0, let thermal {
                    CockpitDraw.roundTick(from: NSPoint(x: x, y: band.minY), to: NSPoint(x: x, y: band.maxY),
                                          width: tick, color: thermal.withAlphaComponent(alpha))
                }
            }
        case .pixel:
            for index in 0..<count {
                let rect = NSRect(x: band.minX + CGFloat(index) * pitch, y: band.minY,
                                  width: max(0.5, pitch - 0.8), height: band.height)
                thermalGhost(index, palette: palette).setFill()
                rect.fill()
                let alpha = CockpitDraw.litAlpha(index: index, count: count, fraction: fraction)
                if alpha > 0, let thermal {
                    thermal.withAlphaComponent(alpha).setFill()
                    rect.fill()
                }
            }
        case .glass, .material:
            let thickness = theme == .glass ? 6 * s : 4
            let rail = NSRect(x: band.minX, y: band.midY - thickness / 2, width: band.width, height: thickness)
            if theme == .glass {
                CockpitDraw.clipping(toCapsule: rail) { drawRail(.temperature, in: rail, palette: palette) }
            } else {
                drawRail(.temperature, in: rail, palette: palette)
            }
        }
        drawLabel(Metric.temperature.label, in: cell, scale: s, color: palette.secondary, alignment: .left,
                  x: x0, width: width)
    }

    private func drawVerticalMeters(_ palette: DocksidePalette) {
        for metric in Metric.allCases {
            let cell = cell(metric)
            guard needsToDraw(cell) else { continue }
            let fullLabels = stage == .pinchedPlus
            let label: String
            if metric == .temperature, fullLabels { label = temperatureUnit.suffix }
            else if metric == .ram, fullLabels { label = memory.status.label }
            else { label = fullLabels ? metric.label : String(metric.label.prefix(1)) }
            let labelColor = metric == .ram && memory.status != .normal ? palette.status(memory.status) : palette.secondary
            let labelSize = min(fullLabels ? 8 : 7, (cell.width - 1) / (CGFloat(label.count) * 0.63))
            drawText(label, in: NSRect(x: cell.minX, y: cell.maxY - 17, width: cell.width, height: 11),
                     font: meterFont(max(5, labelSize), .medium), color: labelColor, alignment: .center)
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
        if metric == .temperature {
            let count = Double(Self.thermalTicks)
            for index in 0..<Self.thermalTicks {
                thermalGhost(index, palette: palette).setFill()
                segment(Double(index) / count, Double(index + 1) / count, thickness: thickness).fill()
            }
            if let celsius = value(.temperature) {
                palette.thermal(celsius).setFill()
                segment(0, thermalFraction, thickness: thickness).fill()
            }
            return
        }
        let color = accent(metric, palette: palette)
        palette.ghost(color).setFill()
        segment(0, 1, thickness: thickness).fill()
        if metric == .ram {
            drawMemory(palette: palette, span: vertical ? rect.height : rect.width) {
                start, end, color, notch in
                color.setFill()
                segment(start, end, thickness: notch ? thickness + 3 : thickness).fill()
            }
        } else {
            color.setFill()
            let end = fraction(metric)
            segment(0, end, thickness: thickness).fill()
            if let head = cometHead(metric), end > 0 {
                let from = max(0, head - 0.22)
                let to = min(end, head)
                if to > from {
                    Self.swapGradient?.draw(in: segment(from, to, thickness: thickness), angle: vertical ? -90 : 180)
                }
            }
        }
    }

    // The same normalized RAM zones, drawn on the pinched and micro rails.
    private func drawMemory(palette: DocksidePalette, span: CGFloat,
                            draw: (Double, Double, NSColor, Bool) -> Void) {
        let memory = self.memory
        let coral = palette.ramPhysical, violet = palette.ramCompressed
        if memory.squeezeStart > 0 { draw(0, memory.squeezeStart, coral, false) }
        if memory.physicalEnd > memory.squeezeStart {
            draw(memory.squeezeStart, memory.physicalEnd, violet.withAlphaComponent(0.5), false)
            let step = max(0.025, 2.6 / max(1, span))
            var band = memory.physicalEnd
            while band > memory.squeezeStart {
                draw(max(memory.squeezeStart, band - step * 0.42), band, violet, false)
                band -= step
            }
        }
        let wall = MemoryGauge.wall
        if memory.swapEnd > wall {
            let scratch = palette.swap(memory.activity)
            draw(wall, memory.swapEnd, scratch, false)
            if let phase = swapPhase(memory.activity) {
                let head = wall + (memory.swapEnd - wall) * phase
                for slice in 0..<5 {
                    let from = max(wall, head - Double(5 - slice) * 0.012)
                    let to = min(memory.swapEnd, head - Double(4 - slice) * 0.012)
                    if to > from {
                        draw(from, to, scratch.blended(withFraction: Double(slice + 1) * 0.12, of: .white) ?? scratch, false)
                    }
                }
            }
        }
        let notch = min(0.055, 0.5 / max(1, span))
        draw(wall - notch, wall + notch, palette.primary, true)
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
        let suffixFont = meterFont(max(5, rect.height * 0.36), .medium)
        let suffixWidth = ceil(textSize(suffix, font: suffixFont).width)
        let units = CGFloat(digits.count) * 6.4 + CGFloat(max(0, digits.count - 1)) * 0.8
        let dot = max(0.35, min(rect.height / 9.1, (rect.width - suffixWidth - 2) / units))
        let pitch = dot * 1.35
        let gridHeight = dot * 9.1
        var x = rect.midX - (dot * units + suffixWidth + 2) / 2
        let y = rect.midY - gridHeight / 2
        let color = accent(.temperature, palette: palette)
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
        let badge: (String, MemoryStatus)?
        let rows: [(String, String)]
        let chart: MeterHoverPanel.Chart?
        if stage == .micro {
            title = "SYSTEM"
            badge = nil
            chart = nil
            rows = Metric.allCases.map { metric in
                (metric == .ram ? memory.status.label : metric.label, valueText(metric))
            }
        } else {
            switch metric {
            case .ram:
                title = "MEMORY"
                badge = (memory.status == .normal ? "NORMAL" : memory.status.label, memory.status)
                chart = .memory(memory, swapHistory)
                rows = [
                    ("Physical used / total", "\(Self.bytes(reading?.memoryUsedBytes)) / \(Self.bytes(reading?.physicalMemoryBytes))"),
                    ("Compressed", Self.bytes(reading?.compressedBytes)),
                    ("Headroom", Self.bytes(memory.headroom)),
                    ("Swap on disk", Self.bytes(reading?.swapUsedBytes)),
                    ("Swap-out", Self.rate(reading?.swapWriteBytesPerSec)),
                    ("Swap written since boot", Self.bytes(reading?.swapWrittenSinceBootBytes)),
                    ("Swap-in", Self.rate(reading?.swapReadBytesPerSec)),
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
                rows = [("Utilization", valueText(metric)), ("Top app", app)]
            }
        }
        hoverPanel.show(title: title, badge: badge, rows: rows, chart: chart,
                        at: anchor, location: location)
    }

    nonisolated private static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f GB", Double(value) / 1_073_741_824)
    }

    /// "18M/s" or "0.8M/s", short enough for the RAM bay's top row.
    private static func compactRate(_ value: Double) -> String {
        let rate = value / 1_000_000
        return String(format: rate < 10 ? "%.1fM/s" : "%.0fM/s", rate)
    }

    private static func rate(_ value: Double?) -> String {
        guard let value else { return "—" }
        let rate = value / 1_000_000
        return String(format: rate < 10 ? "%.1f MB/s" : "%.0f MB/s", rate)
    }

    private func updateAccessibilityValue() {
        func utilization(_ metric: Metric) -> String {
            value(metric).map { "\(Int($0.rounded())) percent" } ?? "unavailable"
        }
        let temp = reading?.temperatureCelsius.map {
            "\(Int(temperatureUnit.displayDegrees($0).rounded())) \(temperatureUnit.spokenUnit)"
        } ?? "unavailable"
        let ram = reading?.memoryPercent.map { percent in
            ["\(Int(percent.rounded())) percent physical memory", caption(.ram)]
                .filter { !$0.isEmpty }.joined(separator: ", ")
        } ?? "unavailable"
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

    func show(title: String, badge: (String, MemoryStatus)?, rows: [(String, String)], chart: Chart?,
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
    private var badge: (String, MemoryStatus)?
    private var rows: [(String, String)] = []
    private var chart: MeterHoverPanel.Chart?

    func update(title: String, badge: (String, MemoryStatus)?, rows: [(String, String)],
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
            let color = palette.status(tier)
            let badgeWidth = ceil(textSize(label, font: headerFont).width) + 12
            let box = NSRect(x: bounds.maxX - 14 - badgeWidth, y: y - 1, width: badgeWidth, height: 17)
            color.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            drawText(label, in: box.insetBy(dx: 3, dy: 1), font: headerFont, color: color, alignment: .center)
        }
        y -= 24
        if case .memory(let memory, let history) = chart {
            drawMemorySummary(memory, in: NSRect(x: 14, y: y + 6, width: width, height: 7), palette: palette)
            drawLegend(in: NSRect(x: 14, y: y - 10, width: width, height: 13), palette: palette)
            y -= 25
            drawText("SWAP-OUT · 60S", in: NSRect(x: 14, y: y - 1, width: width, height: 12),
                     font: .monospacedDigitSystemFont(ofSize: 9, weight: .medium), color: palette.secondary)
            drawSparkline(history, in: NSRect(x: 14, y: y - 26, width: width, height: 22), palette: palette)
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
        // The same zones as the strip: physical RAM to the wall at 85%, swap beyond it.
        let wall = MemoryGauge.wall
        let coral = palette.ramPhysical, violet = palette.ramCompressed
        func span(_ from: Double, _ to: Double, _ color: NSColor) {
            guard to > from else { return }
            color.setFill()
            NSRect(x: rect.minX + rect.width * from, y: rect.minY,
                   width: rect.width * (to - from), height: rect.height).fill()
        }
        span(0, wall, palette.ghost(coral))
        span(wall, 1, palette.ghost(palette.swap(.cold)))
        span(0, memory.squeezeStart, coral)
        span(memory.squeezeStart, memory.physicalEnd, violet)
        span(wall, memory.swapEnd, palette.swap(memory.activity))
        palette.primary.setFill()
        NSRect(x: rect.minX + rect.width * wall - 0.75, y: rect.minY - 2, width: 1.5, height: rect.height + 4).fill()
    }

    /// The legend, each name in the color it paints.
    private func drawLegend(in rect: NSRect, palette: DocksidePalette) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        var x = rect.minX
        for (text, color) in [("App + Wired", palette.ramPhysical), ("Compressed", palette.ramCompressed),
                              ("Free", palette.secondary), ("│", palette.secondary),
                              ("Swap", palette.swap(.cold))] {
            let width = ceil(textSize(text, font: font).width)
            drawText(text, in: NSRect(x: x, y: rect.minY, width: width + 1, height: rect.height), font: font, color: color)
            x += width + (text == "│" ? 6 : 8)
        }
    }

    private func drawSparkline(_ history: [(at: Date, rate: Double?)], in rect: NSRect, palette: DocksidePalette) {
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
        palette.swap(SwapActivity(bytesPerSecond: last.rate)).setStroke()
        stroke.lineWidth = 1.25
        stroke.stroke()
    }
}
