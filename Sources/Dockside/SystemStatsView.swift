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
    private var cometTimer: Timer?
    private var engagementTimer: Timer?
    private var lastCometFrame: TimeInterval?
    private var overloads: [Metric: (pinnedSince: TimeInterval, phase: Double)] = [:]
    private var swapPhase = 0.0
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
    private static let materialCellEdges: [CGFloat] = [0, 0.23, 0.46, 0.77, 1]
    private static let materialInset: CGFloat = 5
    private static let materialTextGap: CGFloat = 3
    private static let temperatureGradient = NSGradient(colors: [.systemGreen, .systemYellow, .systemRed])
    private static let heatGradient = [false, true].map { dark in
        let palette = DocksidePalette(dark: dark)
        return NSGradient(colors: [palette.primary, palette.swap(.trickle), palette.swap(.scratching), palette.swap(.grinding)])
    }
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
        if theme == .pixel { return height * (compact ? 4.30 : 5.19) }
        return height * (compact ? 3.94 : 4.59)
    }

    func update(_ reading: SystemStatsReading) {
        self.reading = reading
        let now = ProcessInfo.processInfo.systemUptime
        for metric in [Metric.cpu, .gpu] {
            if (value(metric) ?? 0) < 99.5 {
                overloads[metric] = nil
            } else if overloads[metric] == nil {
                overloads[metric] = (now, 0)
            }
        }
        if memory.activity == .cold { swapPhase = 0 }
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
        if reset {
            overloads.removeAll()
            swapPhase = 0
        }
        let visible = availableForEffects && !reset
        if !visible { dismissHover() }
        let now = ProcessInfo.processInfo.systemUptime
        let allowsMotion = visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let active = allowsMotion && (overloads.keys.contains { heat($0, now: now) != nil } || hasActiveSwap)
        engagementTimer?.invalidate()
        engagementTimer = nil
        if allowsMotion, !active, let start = overloads.values.map(\.pinnedSince).min() {
            let timer = Timer(timeInterval: max(0.01, start + Self.engageAfter - now), repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibilityChanged() }
            }
            engagementTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        let interval = 1.0 / (theme == .pixel ? 10 : 30)
        if active && cometTimer?.timeInterval != interval {
            cometTimer?.invalidate()
            lastCometFrame = nil
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.advanceComets() }
            }
            cometTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !active {
            cometTimer?.invalidate()
            cometTimer = nil
            lastCometFrame = nil
        }
        needsDisplay = true
    }

    private func heat(_ metric: Metric, now: TimeInterval) -> Double? {
        guard let overload = overloads[metric], now - overload.pinnedSince >= Self.engageAfter else { return nil }
        return min(1, (now - overload.pinnedSince - Self.engageAfter) / Self.fullHeatAfter)
    }

    private func advanceComets() {
        guard availableForEffects, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            visibilityChanged()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastCometFrame.map { min(0.1, now - $0) } ?? 0
        lastCometFrame = now
        for metric in overloads.keys {
            guard let heat = heat(metric, now: now), let phase = overloads[metric]?.phase else { continue }
            overloads[metric]?.phase = (phase + elapsed / (2 - heat * 1.3)).truncatingRemainder(dividingBy: 1)
            if stage != .micro { setNeedsDisplay(cell(metric)) }
        }
        if hasActiveSwap, let cycle = memory.activity.cycle {
            swapPhase = (swapPhase + elapsed / cycle).truncatingRemainder(dividingBy: 1)
            if stage != .micro { setNeedsDisplay(cell(.ram)) }
        }
        if stage == .micro { needsDisplay = true }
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
        min(1, max(0, (value(metric) ?? 0) / (metric == .temperature ? SystemStatsTemperature.fullScale : 100)))
    }

    private func valueText(_ metric: Metric) -> String {
        switch metric {
        case .ram: memory.readout
        case .temperature: temperatureUnit.formatted(value(metric))
        case .cpu, .gpu: value(metric).map { "\(Int($0.rounded()))%" } ?? "--"
        }
    }

    private func color(_ metric: Metric, palette: DocksidePalette, neutral: Bool) -> NSColor {
        switch metric {
        case .ram: return palette.primary
        case .temperature:
            guard let celsius = value(metric), !neutral || celsius >= 65 else { return palette.primary }
            return Self.temperatureGradient?.interpolatedColor(atLocation: celsius / SystemStatsTemperature.fullScale) ?? .systemGreen
        case .cpu, .gpu:
            if let heat = heat(metric, now: ProcessInfo.processInfo.systemUptime) {
                return Self.heatGradient[palette.dark ? 1 : 0]?.interpolatedColor(atLocation: max(0.34, heat))
                    ?? palette.swap(.trickle)
            }
            if neutral, (value(metric) ?? 0) >= 90 { return palette.swap(.trickle) }
            return palette.primary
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
            } else if memory.drag != .normal, memory.activity == .cold, memory.physical > 0,
                      let compressed = reading?.compressedBytes, compressed >= memory.physical / 5 {
                detail = String(format: "%.1fG comp", Double(compressed) / 1_073_741_824)
            } else if memory.swap > 0, reading?.swapWriteBytesPerSec != nil {
                detail = MemoryGauge.shortGB(memory.swap) + " swap idle"
            } else if let headroom = memory.headroom {
                detail = MemoryGauge.shortGB(headroom) + " free"
            } else {
                detail = ""
            }
            return memory.drag == .normal ? detail : [memory.drag.label, detail].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private func cell(_ metric: Metric) -> NSRect {
        if theme == .material, stage == .normal {
            let edges = Self.materialCellEdges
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
        } else if theme == .material {
            let labelFont = stage == .normal ? fittedFont(
                Metric.temperature.label, width: materialLabelWidth(cell(.cpu).width),
                size: min(10, bounds.height * 0.19), weight: .regular
            ) : nil
            for metric in Metric.allCases where needsToDraw(cell(metric)) {
                drawMaterial(metric, palette: palette, sharedLabelFont: labelFont)
            }
        } else {
            for metric in Metric.allCases where needsToDraw(cell(metric)) { drawLegacy(metric, palette: palette) }
        }
    }

    private func materialLabelWidth(_ cellWidth: CGFloat) -> CGFloat {
        max(0, (cellWidth - 2 * Self.materialInset - Self.materialTextGap) * 0.46)
    }

    private func drawMaterial(_ metric: Metric, palette: DocksidePalette, sharedLabelFont: NSFont?) {
        let cell = cell(metric)
        let compact = stage == .compact
        let h = cell.height
        let x = cell.minX + Self.materialInset
        let w = cell.width - 2 * Self.materialInset
        let label = metric == .ram && compact ? memory.drag.label : metric.label
        let labelColor = metric == .ram ? (memory.drag == .normal ? palette.secondary : palette.drag(memory.drag)) : palette.secondary
        let value = valueText(metric)
        let reference = metric == .temperature ? "100" + temperatureUnit.suffix : (metric == .ram ? "+100G" : "100%")
        let labelWidth = compact ? w : materialLabelWidth(cell.width)
        let valueWidth = compact ? w : w - labelWidth - Self.materialTextGap
        let valueFont = fittedFont(reference, width: valueWidth, size: min(12, h * 0.21))
        let labelFont = sharedLabelFont ?? fittedFont(label, width: labelWidth, size: min(10, h * 0.19), weight: .regular)
        let labelHeight = ceil(fontHeight(labelFont)) + 1
        let valueHeight = ceil(fontHeight(valueFont)) + 1
        let railHeight: CGFloat = 3
        let railY, valueY, labelY: CGFloat
        if compact {
            let height = railHeight + 4 + valueHeight + 2 + labelHeight
            railY = (h - height) / 2
            valueY = railY + railHeight + 4
            labelY = valueY + valueHeight + 2
        } else {
            railY = h * 0.48 - railHeight / 2
            valueY = h * 0.61
            labelY = valueY + (valueHeight - labelHeight) / 2
        }
        drawText(label, in: NSRect(x: x, y: labelY, width: labelWidth, height: labelHeight),
                 font: labelFont, color: labelColor, alignment: compact ? .center : .left)
        drawText(value, in: NSRect(x: x + w - valueWidth, y: valueY, width: valueWidth, height: valueHeight),
                 font: valueFont, color: valueColor(metric, palette: palette), alignment: compact ? .center : .right)
        drawRail(metric, in: NSRect(x: x, y: railY, width: w, height: railHeight), palette: palette)
        if !compact {
            let caption = caption(metric)
            drawText(caption, in: NSRect(x: x, y: h * 0.15, width: w, height: 12),
                     font: fittedFont(caption, width: w, size: min(9, h * 0.18), weight: .regular),
                     color: palette.tertiary)
        }
        if metric != .cpu {
            palette.border.setFill()
            NSRect(x: cell.minX, y: 10, width: 0.5, height: max(0, h - 20)).fill()
        }
    }

    private func drawVerticalMeters(_ palette: DocksidePalette) {
        for metric in Metric.allCases {
            let cell = cell(metric)
            guard needsToDraw(cell) else { continue }
            let fullLabels = stage == .pinchedPlus
            let label: String
            if metric == .temperature, fullLabels { label = temperatureUnit.suffix }
            else if metric == .ram, fullLabels { label = memory.drag.label }
            else { label = fullLabels ? metric.label : String(metric.label.prefix(1)) }
            let labelColor = metric == .ram && memory.drag != .normal ? palette.drag(memory.drag) : palette.secondary
            let labelSize = min(fullLabels ? 8 : 7, (cell.width - 1) / (CGFloat(label.count) * 0.63))
            drawText(label, in: NSRect(x: cell.minX, y: cell.maxY - 17, width: cell.width, height: 11),
                     font: meterFont(max(5, labelSize), .medium), color: labelColor, alignment: .center)
            drawRail(metric, in: NSRect(x: cell.midX - 1.5, y: 8, width: 3, height: max(0, cell.height - 26)),
                     palette: palette, vertical: true)
        }
    }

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
        palette.track.setFill()
        segment(0, 1, thickness: 1).fill()
        if metric == .ram {
            drawMemory(palette: palette, span: vertical ? rect.height : rect.width) {
                start, end, color, notch in
                color.setFill()
                segment(start, end, thickness: notch ? thickness + 3 : thickness).fill()
            }
        } else {
            color(metric, palette: palette, neutral: true).setFill()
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

    // The same normalized RAM zones are drawn on straight rails, vertical bars and legacy arches.
    private func drawMemory(palette: DocksidePalette, span: CGFloat,
                            draw: (Double, Double, NSColor, Bool) -> Void) {
        let memory = self.memory
        let base = palette.primary
        if memory.squeezeStart > 0 { draw(0, memory.squeezeStart, base, false) }
        if memory.physicalEnd > memory.squeezeStart {
            draw(memory.squeezeStart, memory.physicalEnd, base.withAlphaComponent(0.5), false)
            let step = max(0.025, 2.6 / max(1, span))
            var band = memory.physicalEnd
            while band > memory.squeezeStart {
                draw(max(memory.squeezeStart, band - step * 0.42), band, base, false)
                band -= step
            }
        }
        let wall = MemoryGauge.wall
        if memory.swapEnd > wall {
            let scratch = palette.swap(memory.activity)
            draw(wall, memory.swapEnd, scratch, false)
            if cometTimer != nil, memory.activity != .cold {
                let head = wall + (memory.swapEnd - wall) * swapPhase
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
        guard cometTimer != nil, heat(metric, now: ProcessInfo.processInfo.systemUptime) != nil,
              let phase = overloads[metric]?.phase, phase < 0.7 else { return nil }
        return phase / 0.7 * 1.22
    }

    private func drawLegacy(_ metric: Metric, palette: DocksidePalette) {
        let cell = cell(metric)
        let h = cell.height
        let w = min(cell.width - 6, h * (stage == .compact ? 0.84 : 0.92))
        let rect = NSRect(x: cell.midX - w / 2, y: 0, width: w, height: h)
        if metric == .temperature {
            if theme == .pixel {
                drawPixelTemperature(in: NSRect(x: rect.minX, y: h * 0.32, width: w, height: h * 0.35), palette: palette)
            } else {
                let reference = "100" + temperatureUnit.suffix
                drawText(valueText(metric), in: NSRect(x: rect.minX, y: h * 0.49, width: w, height: h * 0.25),
                         font: fittedFont(reference, width: w, size: min(12, h * 0.22)),
                         color: valueColor(metric, palette: palette), alignment: .center)
            }
            drawRail(metric, in: NSRect(x: rect.minX, y: h * 0.32 - 2, width: w, height: 3), palette: palette)
        } else {
            let line = h * 0.064
            let center = CGPoint(x: cell.midX, y: h * 0.37)
            let radius = min((w - line) / 2, h * 0.53)
            drawArch(metric, center: center, radius: radius, line: line, palette: palette)
            let textWidth = min(w - 2, radius * 1.35)
            drawText(valueText(metric), in: NSRect(x: cell.midX - textWidth / 2, y: h * 0.34,
                                                    width: textWidth, height: h * 0.25),
                     font: fittedFont(metric == .ram ? "+100G" : "100%", width: textWidth, size: min(12, h * 0.21)),
                     color: valueColor(metric, palette: palette), alignment: .center)
        }
        let label = metric == .ram ? memory.drag.label : metric.label
        let labelColor = metric == .ram && memory.drag != .normal ? palette.drag(memory.drag) : palette.secondary
        drawText(label, in: NSRect(x: rect.minX, y: h * 0.11, width: w, height: h * 0.22),
                 font: meterFont(min(10, h * 0.17), .medium), color: labelColor, alignment: .center)
    }

    private func drawArch(_ metric: Metric, center: CGPoint, radius: CGFloat, line: CGFloat, palette: DocksidePalette) {
        guard radius > 0 else { return }
        func point(_ position: Double, radius: CGFloat) -> CGPoint {
            let angle = .pi * (1 - position)
            return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
        }
        func arc(_ from: Double, _ to: Double, _ color: NSColor, _ notch: Bool = false) {
            guard to > from else { return }
            color.setStroke()
            if notch {
                let stroke = NSBezierPath()
                stroke.move(to: point(MemoryGauge.wall, radius: radius - line))
                stroke.line(to: point(MemoryGauge.wall, radius: radius + line))
                stroke.lineWidth = 1
                stroke.stroke()
            } else if theme == .glass {
                let path = NSBezierPath()
                path.move(to: point(from, radius: radius))
                path.appendArc(withCenter: center, radius: radius, startAngle: 180 * (1 - from),
                               endAngle: 180 * (1 - to), clockwise: true)
                path.lineWidth = line
                path.stroke()
            } else {
                let count = theme == .ticks ? 15 : max(11, Int(.pi * radius / (line + 0.7)))
                for index in 0..<count {
                    let start = Double(index) / Double(count)
                    let end = Double(index + 1) / Double(count)
                    let overlap = min(to, end) - max(from, start)
                    guard overlap > 0 else { continue }
                    let pos = (start + end) / 2
                    let opacity = CGFloat(min(1, overlap * Double(count)))
                    if theme == .ticks {
                        let tick = NSBezierPath()
                        tick.move(to: point(pos, radius: radius - line * 0.55))
                        tick.line(to: point(pos, radius: radius + line * 0.55))
                        tick.lineWidth = line * 0.55
                        tick.lineCapStyle = .round
                        color.withAlphaComponent(opacity * color.alphaComponent).setStroke()
                        tick.stroke()
                    } else {
                        color.withAlphaComponent(opacity * color.alphaComponent).setFill()
                        for row in 0..<2 {
                            let p = point(pos, radius: radius - CGFloat(row) * line)
                            NSRect(x: p.x - line * 0.43, y: p.y - line * 0.43, width: line * 0.86, height: line * 0.86).fill()
                        }
                    }
                }
            }
        }
        arc(0, 1, palette.track)
        if metric == .ram {
            drawMemory(palette: palette, span: .pi * radius, draw: arc)
        } else {
            let fill = color(metric, palette: palette, neutral: false)
            arc(0, fraction(metric), fill)
            if let head = cometHead(metric) {
                for slice in 0..<6 {
                    let start = max(0, head - Double(6 - slice) * 0.035)
                    let end = min(fraction(metric), head - Double(5 - slice) * 0.035)
                    arc(start, end, fill.blended(withFraction: Double(slice + 1) * 0.12, of: .white) ?? fill)
                }
            }
        }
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
        let color = celsius == nil ? palette.tertiary : color(.temperature, palette: palette, neutral: false)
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

    private func fittedFont(_ reference: String, width: CGFloat, size: CGFloat,
                            weight: NSFont.Weight = .medium) -> NSFont {
        let base = meterFont(size, weight)
        let measured = ceil(textSize(reference, font: base).width)
        if measured <= width { return base }
        return meterFont(max(5, size * width / max(1, measured)), weight)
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
        let badge: (String, MemoryDrag)?
        let rows: [(String, String)]
        let chart: MeterHoverPanel.Chart?
        if stage == .micro {
            title = "SYSTEM"
            badge = nil
            chart = nil
            rows = Metric.allCases.map { metric in
                (metric == .ram ? memory.drag.label : metric.label, valueText(metric))
            }
        } else {
            switch metric {
            case .ram:
                title = "MEMORY"
                badge = (memory.drag == .normal ? "NORMAL" : memory.drag.label, memory.drag)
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

    func show(title: String, badge: (String, MemoryDrag)?, rows: [(String, String)], chart: Chart?,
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
    private var badge: (String, MemoryDrag)?
    private var rows: [(String, String)] = []
    private var chart: MeterHoverPanel.Chart?

    func update(title: String, badge: (String, MemoryDrag)?, rows: [(String, String)],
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
            let color = palette.drag(tier)
            let badgeWidth = ceil(textSize(label, font: headerFont).width) + 12
            let box = NSRect(x: bounds.maxX - 14 - badgeWidth, y: y - 1, width: badgeWidth, height: 17)
            color.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            drawText(label, in: box.insetBy(dx: 3, dy: 1), font: headerFont, color: color, alignment: .center)
        }
        y -= 24
        if case .memory(let memory, let history) = chart {
            drawMemorySummary(memory, in: NSRect(x: 14, y: y + 6, width: width, height: 7), palette: palette)
            drawText("App + Wired  ·  Compressed  ·  Free  │  Swap",
                     in: NSRect(x: 14, y: y - 10, width: width, height: 13),
                     font: .monospacedDigitSystemFont(ofSize: 9, weight: .regular), color: palette.secondary)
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
        // Show physical used/free to scale across the physical segment on the detailed card.
        let wall = MemoryGauge.wall
        let used = wall * (memory.percent ?? 0) / 100
        let compressed = memory.physical > 0
            ? min(used, wall * Double(memory.reading?.compressedBytes ?? 0) / Double(memory.physical)) : 0
        func span(_ from: Double, _ to: Double, _ color: NSColor) {
            color.setFill()
            NSRect(x: rect.minX + rect.width * from, y: rect.minY,
                   width: rect.width * (to - from), height: rect.height).fill()
        }
        span(0, 1, palette.track)
        span(0, used - compressed, palette.primary.withAlphaComponent(0.85))
        span(used - compressed, used, palette.primary.withAlphaComponent(0.50))
        span(wall, memory.swapEnd, palette.swap(memory.activity))
        palette.primary.setFill()
        NSRect(x: rect.minX + rect.width * wall - 0.5, y: rect.minY - 2, width: 1, height: rect.height + 4).fill()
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
