#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT

cat "$repo_root/Sources/Dockside/Usage.swift" \
    "$repo_root/Sources/Dockside/BubblePanel.swift" \
    "$repo_root/Sources/Dockside/SystemStatsView.swift" > "$temp_dir/BubblePanelCheck.swift"
cat >> "$temp_dir/BubblePanelCheck.swift" <<'SWIFT'
import CoreText

extension BubblePanel {
    fileprivate var checkBubble: BubbleView { bubbleView }
    fileprivate var checkHover: HoverCardPanel { hoverCard }
}

extension BubbleView {
    fileprivate var checkMeters: UsageMetersView { meters }
}

extension HoverCardView {
    fileprivate var checkRows: HoverCardRowsView { rows }
}

extension SystemStatsView {
    fileprivate func checkCometTimer() {
        let at = Date()
        var reading = SystemStatsReading(cpuPercent: 99.5, gpuPercent: 92, sampledAt: at)
        setStage(.compact, location: nil)
        update(reading)
        let start = pinnedSince[.cpu]!
        updateAnimations(now: start + 4.99, allowsMotion: true)
        assert(animationTimer == nil && nextEngagementAt == start + 5,
               "A brief spike must glow without running a comet timer")
        updateAnimations(now: start + 5, allowsMotion: true)
        let comet = animationTimer!
        assert(comet.isValid && comet.timeInterval == 1.0 / 24.0 && engagementTimer == nil)
        assert(cometPhase(.cpu, now: start + 5) == 0 && cometPhase(.gpu, now: start + 5) == nil)
        assert(abs(cometPhase(.cpu, now: start + 5.8)! - 0.5) < 0.0001)

        // Apply the motion preference through the same update path as the workspace notification.
        updateAnimations(now: start + 5.8, allowsMotion: false)
        assert(!comet.isValid && animationTimer == nil && engagementTimer == nil)
        assert(cometPhase(.cpu, now: start + 5.8) == nil)

        updateAnimations(now: start + 5.8, allowsMotion: true)
        let hiddenComet = animationTimer!
        isHidden = true
        assert(!hiddenComet.isValid && animationTimer == nil && engagementTimer == nil)
        isHidden = false

        reading.swapWriteBytesPerSec = 64_000_000
        update(reading)
        updateAnimations(now: start + 6, allowsMotion: true)
        let overlappingComet = animationTimer!
        reading.cpuPercent = 99
        self.reading = reading
        pinnedSince[.cpu] = nil
        updateAnimations(now: start + 6, allowsMotion: true)
        assert(!overlappingComet.isValid && animationTimer?.timeInterval == 1,
               "Swap chevrons alone should only tick once per second")
        visibilityChanged(reset: true)
        assert(animationTimer == nil && engagementTimer == nil)
    }

    fileprivate func startCheckComet() {
        let now = ProcessInfo.processInfo.systemUptime
        pinnedSince[.cpu] = now - 5.45
        updateAnimations(now: now, allowsMotion: true)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let selectedTheme: DocksideTheme = .material
    let selectedTemperatureUnit: TemperatureUnit = .system
    @objc func toggleOpenAtLogin(_ sender: NSMenuItem) {}
    @objc func selectTheme(_ sender: NSMenuItem) {}
    @objc func selectTemperatureUnit(_ sender: NSMenuItem) {}
}

@main
struct CompactLayoutCheck {
    @MainActor static func main() {
        // Four accounts, seven readings: Claude and Work have a five-hour and a weekly window,
        // Codex only a weekly one, Gemini both. The bubble groups them by account.
        let readings = [
            UsageReading.empty("Claude 5h", provider: .claude),
            UsageReading.empty("Claude", provider: .claude),
            UsageReading.empty("Work 5h", provider: .feed(colorHex: nil)),
            UsageReading.empty("Work", provider: .feed(colorHex: nil)),
            UsageReading.empty("Codex", provider: .codex),
            UsageReading.empty("Gemini 5h", provider: .gemini),
            UsageReading.empty("Gemini", provider: .gemini)
        ]
        let groups = BubblePanel.groups(readings)
        assert(groups.map(\.name) == ["Claude", "Work", "Codex", "Gemini"], "\(groups.map(\.name))")
        assert(groups.map { $0.fiveHour != nil } == [true, true, false, true])
        assert(groups.map { $0.weekly != nil } == [true, true, true, true])
        assert(groups[2].weekly?.label == "Codex" && groups[2].fiveHour == nil)
        // An account with only a five-hour reading keeps it in the five-hour slot.
        let only = BubblePanel.groups([UsageReading.empty("Solo 5h", provider: .claude)])
        assert(only.count == 1 && only[0].fiveHour != nil && only[0].weekly == nil && only[0].name == "Solo")
        // Keys are the account when there is one, so a name that merely ends in " 5h" stays apart.
        let keyed = BubblePanel.groups([
            UsageReading(label: "Work", provider: .claude, duration: 7 * 86400, used: 1, resetsAt: nil,
                         observedAt: nil, stateIsOK: false, account: "feed:Work", isWeekly: true),
            UsageReading(label: "Work 5h", provider: .claude, duration: 7 * 86400, used: 1, resetsAt: nil,
                         observedAt: nil, stateIsOK: false, account: "feed:Work 5h", isWeekly: true)
        ])
        assert(keyed.map(\.name) == ["Work", "Work 5h"])
        assert(keyed.allSatisfy { $0.weekly != nil && $0.fiveHour == nil })

        // Normal geometry, from the spec at 48, 50 and 58 points.
        for (height, column, inset, gap, total): (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) in
            [(48, 118, 12.5, 15, 542), (50, 122, 13, 16, 562), (58, 138, 15, 18, 636)] {
            let layout = BubblePanel.normalLayout(height: height, count: 4)
            assert(layout.columnWidth == column && layout.inset == inset && layout.gap == gap && layout.width == total,
                   "\(height)pt: \(layout)")
            let s = BubblePanel.scale(height)
            let space = layout.columnWidth - 84 * s
            let percentFont = fittedMeterFont("100%", width: space, size: 14.5 * s, weight: .bold)
            assert(ceil(textSize("100%", font: percentFont).width) <= space,
                   "\(height)pt percent column must fit a bold 100%")
        }
        let normal = BubblePanel.normalMinimum(height: 58, count: groups.count)
        assert(normal == 636)

        let compact = BubblePanel.compactMeterLayout(available: 194, count: 4)!
        assert(BubblePanel.compactMinimum(count: 4) == 194)
        assert(compact.meterWidth == 40 && compact.gap == 6 && compact.width == 194)
        assert(BubblePanel.compactMeterLayout(available: 193, count: 4) == nil)
        for (count, cap) in [(1, 216), (2, 216), (3, 216), (4, 224), (5, 278), (6, 332), (7, 386)] {
            let layout = BubblePanel.compactMeterLayout(available: 1000, count: count)!
            assert(layout.width == CGFloat(cap), "\(count): \(layout.width)")
            if count >= 4 { assert(layout.meterWidth == 46) }
        }
        assert(BubblePanel.barsWidth(count: 4) == 58)

        // Compact stacks: 70% of the cell, capped at 36pt; a pair is five-hour, 4pt, weekly.
        for (cell, span, fiveHour, weekly): (CGFloat, CGFloat, CGFloat, CGFloat) in
            [(40, 28, 6, 18), (46, 32, 7, 21), (184.0 / 3, 36, 8, 24), (96, 36, 8, 24), (200, 36, 8, 24)] {
            let stack = BubblePanel.compactStackLayout(meterWidth: cell)
            assert(stack.span == span && stack.gap == 4 && stack.fiveHour == fiveHour && stack.weekly == weekly,
                   "\(cell)pt cell: \(stack)")
        }
        for count in 1...7 {
            for available in stride(from: BubblePanel.compactMinimum(count: count), through: 420, by: 0.5) {
                let layout = BubblePanel.compactMeterLayout(available: available, count: count)!
                let stack = BubblePanel.compactStackLayout(meterWidth: layout.meterWidth)
                let context = "\(count) accounts in \(available)pt: \(stack)"
                assert(stack.span >= 28 && stack.span <= 36 && stack.span == stack.span.rounded(), context)
                assert(stack.fiveHour + stack.gap + stack.weekly == stack.span, context)
                assert((6...8).contains(stack.fiveHour) && stack.weekly >= stack.fiveHour * 2.5, context)
                // Pace ticks reach 1pt past each stack: 2pt stays between a pair's ticks, and at
                // least 4.5pt between a tick and its cell edge after quarter-point pixel snapping.
                assert(stack.gap - 2 >= 2, context)
                assert((layout.meterWidth - stack.span) / 2 - 1.25 >= 4.5, context)
            }
        }

        let height: CGFloat = 58
        func left(_ width: CGFloat, _ previous: DockStage? = nil) -> DockStage {
            BubblePanel.stage(available: width, previous: previous, height: height, readings: readings)
        }
        let leftStages: [(CGFloat, DockStage, DockStage)] = [
            (normal, .normal, .compact), (194, .compact, .pinchedPlus), (103, .pinchedPlus, .pinched),
            (48, .pinched, .micro), (28, .micro, .hidden)
        ]
        for (minimum, wider, narrower) in leftStages {
            assert(left(minimum) == wider)
            assert(left(minimum - 0.01, wider) == narrower)
            assert(left(minimum + 5.99, narrower) == narrower)
            assert(left(minimum + 6, narrower) == wider)
        }
        // Never above the Dock: whatever the room, the chosen stage's own minimum fits it.
        for width in stride(from: CGFloat(0), through: 700, by: 1) {
            let stage = left(width)
            let needed: CGFloat
            switch stage {
            case .normal: needed = normal
            case .compact: needed = 194
            case .pinchedPlus: needed = 103
            case .pinched: needed = 48
            case .micro: needed = 28
            default: needed = 0
            }
            assert(needed <= width, "\(stage) needs \(needed) in \(width)")
        }

        let desktop = DockButton(provider: "com.example", providerSession: UUID().uuidString,
                                 buttonID: "com.example.desktop", presentation: .desktopStrip,
                                 label: "Show Desktop", tooltip: "", enabled: true, toggled: false,
                                 symbol: nil, registrationOrder: 0)
        _ = NSApplication.shared
        // At 2x, 50.26pt becomes 50.5pt and needs 566pt for the full normal layout.
        for (available, stage, width): (CGFloat, DockStage, CGFloat) in [(562, .compact, 224), (566, .normal, 566)] {
            let dock = DockLocation(frame: NSRect(x: available + 12, y: 4, width: 400, height: 50.26),
                                    orientation: .bottom, screenFrame: NSRect(x: 0, y: 0, width: 1200, height: 800),
                                    backingScale: 2)
            let placement = BubblePanel.placement(at: dock, previous: nil, readings: readings)
            let view = UsageMetersView(frame: NSRect(origin: .zero, size: placement.frame.size))
            view.readings = readings
            view.stage = placement.stage
            assert(hasInk(view, view.bounds), "Fractional Dock height blanked the four-account bubble")
            assert(view.stage == stage && view.bounds.size == NSSize(width: width, height: 50.5),
                   "\(available)pt: expected \(stage) at \(width)×50.5, got \(view.stage) at \(view.bounds.size)")
            let drawingWidth = stage == .normal
                ? BubblePanel.normalMinimum(height: view.bounds.height, count: groups.count)
                : BubblePanel.compactMeterLayout(available: view.bounds.width, count: groups.count)!.width
            assert(drawingWidth == placement.frame.width && view.bounds.height == placement.frame.height)
        }
        do {
            let now = Date()
            let view = UsageMetersView(frame: NSRect(x: 0, y: 0, width: 103, height: 50))
            view.readings = readings
            view.readings[0] = UsageReading(label: "Claude 5h", provider: .claude, duration: 5 * 3600,
                                            used: 100, resetsAt: now.addingTimeInterval(3600),
                                            observedAt: now, stateIsOK: true)
            view.now = now
            view.stage = .pinchedPlus
            view.theme = .ticks
            view.appearance = NSAppearance(named: .darkAqua)
            let region = NSRect(x: 5, y: 25, width: 38, height: 17)
            let expected = HeroTextCheckView(frame: view.bounds)
            assert(ceil(textSize("100%", font: expected.font).width) <= region.width)
            let glyphs = pixels(of: expected, region: region, minimumAlpha: 0.04)
            assert(!glyphs.isEmpty && pixels(of: view, region: region, minimumAlpha: 0.04) == glyphs,
                   "Pinched+ hero did not draw the complete 100%")
        }
        let statsView = SystemStatsView(frame: .zero)
        statsView.appearance = NSAppearance(named: .darkAqua)
        assert(DocksideTheme.allCases == [.material, .glass, .pixel, .ticks])
        assert(DocksideTheme.allCases.filter(\.usesGlass) == [.glass, .pixel, .ticks])
        assert(DocksidePalette.cornerRadius(height: 58) == 10 && DocksidePalette.cornerRadius(height: 48) == 8)
        let backdrop = GlassBackdropView(contentView: NSView(), cornerRadius: 15)
        backdrop.setTheme(.pixel)
        for (height, radius): (CGFloat, CGFloat) in [(48, 12), (58, 15)] {
            backdrop.frame = NSRect(x: 0, y: 0, width: 120, height: height)
            backdrop.layoutSubtreeIfNeeded()
            if #available(macOS 26.0, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                let glass = backdrop.subviews.compactMap { $0 as? NSGlassEffectView }.first
                assert(glass?.cornerRadius == radius && glass?.contentView?.layer?.cornerRadius == radius)
            }
        }
        for theme in DocksideTheme.allCases {
            statsView.setTheme(theme)
            // One proportional width in every theme: 7.44x normal, 5.80x compact.
            assert(abs(statsView.width(for: 50, compact: false) - 372) < 0.001)
            assert(abs(statsView.width(for: 58, compact: false) - 431.52) < 0.001)
            assert(abs(statsView.width(for: 50, compact: true) - 290) < 0.001)
            for (height, pinchedPlus): (CGFloat, CGFloat) in [(58, 120), (48, 110)] {
                let normal = statsView.width(for: height, compact: false)
                let compact = statsView.width(for: height, compact: true)
                let desktopWidth = StripLayout.desktopWidth(for: height)
                func right(_ width: CGFloat, _ previous: DockStage? = nil) -> StripLayout {
                    let layout = StripLayout.bottom(available: width, height: height, previous: previous,
                                                    buttons: [desktop], normal: normal, compact: compact)
                    assert(layout.width(itemHeight: height) <= width)
                    return layout
                }
                let stages: [(CGFloat, DockStage, DockStage)] = [
                    (normal + desktopWidth, .normal, .compact),
                    (compact + desktopWidth, .compact, .pinchedPlus),
                    (pinchedPlus, .pinchedPlus, .pinched),
                    (80, .pinched, .pinchedStatsOnly),
                    (48, .pinchedStatsOnly, .micro),
                    (28, .micro, .hidden)
                ]
                for (minimum, wider, narrower) in stages {
                    assert(right(minimum).stage == wider,
                           "\(theme) at \(height)pt, width \(minimum): \(right(minimum).stage) instead of \(wider)")
                    assert(right(minimum - 0.01, wider).stage == narrower)
                    assert(right(minimum + 5.99, narrower).stage == narrower)
                    assert(right(minimum + 6, narrower).stage == wider)
                }
                assert(right(80).buttons == [desktop] && right(80).desktopWidth == 22)
                assert(right(79.99).buttons.isEmpty)
                assert(right(28).statsWidth == 24)

                for (width, stage): (CGFloat, DockStage) in [(pinchedPlus - 26, .pinchedPlus), (58, .pinched)] {
                    let layout = StripLayout.bottom(available: width, height: height, previous: nil,
                                                    buttons: [], normal: normal, compact: compact)
                    assert(layout.stage == stage && layout.statsWidth == width && layout.desktopWidth == 0,
                           "\(theme) at \(height)pt should fit \(stage) in \(width)pt without a desktop button")
                    assert(layout.buttons.isEmpty && layout.width(itemHeight: height) == width)
                }
            }
            let usage = UsageMetersView(frame: .zero)
            usage.readings = readings
            usage.theme = theme
            for (stage, width): (DockStage, CGFloat) in [(.compact, 194), (.pinchedPlus, 103), (.pinched, 48), (.micro, 28)] {
                usage.frame = NSRect(x: 0, y: 0, width: width, height: 50)
                usage.stage = stage
                assert(hasInk(usage, usage.bounds), "\(theme) \(stage) blanked the usage bubble")
            }
            checkCompactStacks(theme: theme)
            checkCockpit(theme: theme)
            checkUtilizationLoad(theme: theme)
            checkBankedResetCount(theme: theme)
        }
        checkAccountHeaders()

        // History is driven by sample time, including the 60-second boundary and clock resets.
        let now = Date()
        func sample(_ elapsed: TimeInterval, _ cpu: Double?, _ gpu: Double?) -> SystemStatsReading {
            SystemStatsReading(cpuPercent: cpu, gpuPercent: gpu, sampledAt: now.addingTimeInterval(elapsed))
        }
        statsView.update(sample(0, 85, 44))
        statsView.update(sample(1, 16, 95))
        statsView.update(sample(60, 22, 68))
        assert(statsView.peakPercent(for: .cpu) == 85 && statsView.peakPercent(for: .gpu) == 95)
        statsView.update(sample(60.5, 21, 42))
        assert(statsView.peakPercent(for: .cpu) == 22 && statsView.peakPercent(for: .gpu) == 95)
        statsView.update(sample(61.5, 22, nil))
        assert(statsView.peakPercent(for: .gpu) == 68)
        statsView.update(sample(58, 8, 12))
        assert(statsView.peakPercent(for: .cpu) == 8 && statsView.peakPercent(for: .gpu) == 12)
        statsView.visibilityChanged(reset: true)
        assert(statsView.peakPercent(for: .cpu) == nil && statsView.peakPercent(for: .gpu) == nil)
        SystemStatsView(frame: NSRect(x: 0, y: 0, width: 290, height: 50)).checkCometTimer()

        var load = SystemStatsReading(memoryPercent: 91, temperatureCelsius: 51.7, swapUsedBytes: 0,
                                      swapWriteBytesPerSec: 5_000_000, swapReadBytesPerSec: 5_000_000,
                                      memoryPressureLevel: .warning, sampledAt: now)
        func accessibilityContains(_ text: String) -> Bool {
            (statsView.accessibilityValue() as? String)?.contains(text) == true
        }
        for step in 0...2 {
            load.sampledAt = now.addingTimeInterval(Double(step))
            statsView.update(load)
            assert(accessibilityContains(step == 2 ? "FLOODED, SSD 5M/s" : "SPILLING, SSD 5M/s"))
        }
        statsView.visibilityChanged(reset: true)
        assert(accessibilityContains("SPILLING, SSD 5M/s"))
        load.memoryPressureLevel = .critical
        load.swapWriteBytesPerSec = 0
        load.swapReadBytesPerSec = 0
        statsView.update(load)
        assert(accessibilityContains("FULL, SSD IDLE"))
        statsView.setTemperatureUnit(.fahrenheit)
        assert(accessibilityContains("125 degrees Fahrenheit"))
        statsView.setTemperatureUnit(.celsius)
        assert(accessibilityContains("52 degrees Celsius"))

        for alignment: NSTextAlignment in [.natural, .justified] {
            let view = AlignmentCheckView(frame: NSRect(x: 0, y: 0, width: 60, height: 24))
            view.alignment = alignment
            assert(containsColor(.black, in: view), "Text did not render with \(alignment) alignment")
        }

        let screen = CGRect(x: -900, y: 200, width: 900, height: 500)
        let location = DockLocation(frame: CGRect(x: -720.3, y: 204, width: 580, height: 58),
                                    orientation: .bottom, screenFrame: screen, backingScale: 2)
        assert(location.plateY == screen.minY)
        let snapped = location.snapped(CGRect(x: -710.34, y: 200.1, width: 43.13, height: 58))
        assert(snapped == CGRect(x: -710.5, y: 200, width: 43.5, height: 58))
        let hover = location.hoverFrame(size: CGSize(width: 280, height: 300), x: -20, above: 695)
        assert(hover.maxX == screen.maxX && hover.maxY == screen.maxY)
        let below = location.hoverFrame(size: CGSize(width: 280, height: 300), x: -999, above: 100)
        assert(below.minX == screen.minX && below.minY == screen.minY)
        for orientation in [DockOrientation.left, .right] {
            let low = DockLocation(frame: CGRect(x: -100, y: 245, width: 48, height: 300),
                                   orientation: orientation, screenFrame: screen)
            var higher = low.frame
            higher.origin.y += 12
            let high = DockLocation(frame: higher, orientation: orientation, screenFrame: screen)
            assert(StripLayout.side(location: low, gap: 8, buttons: [desktop]).buttons.isEmpty)
            assert(StripLayout.side(location: high, gap: 8, buttons: [desktop]).buttons == [desktop])
        }
        print("Dock ladders with and without desktop, four grouped accounts at 48/50/58pt, compact and pinched cells, compact stack widths and tick clearance, never above the Dock, account headers, banked reset count and hover, hysteresis, backing pixels, hover clamping, glass corners, cockpit colors and disjoint bands, RAM colors and captions, retained stats and text alignment passed")
    }

    @MainActor private static func checkAccountHeaders() {
        let accounts = try! JSONDecoder().decode([FeedAccount].self, from: Data("""
        [{"name":"Team","maker":"anthropic","state":"ok","at":"2099-12-04T20:00:00Z","color":"#267A54",
          "windows":[{"label":"5 hours","used":42,"resetsAt":"2099-12-04T23:00:00Z"},
                     {"label":"week","used":61,"resetsAt":"2099-12-09T20:00:00Z"}]},
         {"name":"Studio","maker":"Anthropic","state":"unavailable"},
         {"name":"Work","maker":42}]
        """.utf8))
        let readings = [UsageReading.empty("Claude", provider: .claude)]
            + UsageClient.feedReadings(from: accounts, names: ["Team", "Studio", "Codex", "Gemini", "Work"])
        let groups = BubblePanel.groups(readings)
        assert(groups.map(\.icon) == [.claude, .claude, .claude, .codex, .antigravity, nil])
        assert(groups[1].provider == .feed(colorHex: "#267A54"))
        let panel = BubblePanel()
        panel.update(readings)
        let bubble = panel.checkBubble
        let view = bubble.checkMeters
        view.now = UsageDate.parse("2099-12-04T20:00:00Z")
        for dark in [true, false] {
            let palette = DocksidePalette(dark: dark)
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for stage in [DockStage.normal, .compact] {
                bubble.setStage(stage)
                let height: CGFloat = 50
                let compact = stage == .compact
                let normal = BubblePanel.normalLayout(height: height, count: groups.count)
                let compactWidth = BubblePanel.compactMinimum(count: groups.count)
                let narrow = BubblePanel.compactMeterLayout(available: compactWidth, count: groups.count)!
                let width = compact ? narrow.width : normal.width
                let cellWidth = compact ? narrow.meterWidth : normal.columnWidth
                let cellStep = cellWidth + (compact ? narrow.gap : normal.gap)
                let inset = compact ? narrow.inset : normal.inset
                view.frame = NSRect(x: 0, y: 0, width: width, height: height)
                let rendered = render(view)
                func header(_ index: Int) -> NSRect {
                    NSRect(x: inset + CGFloat(index) * cellStep, y: 33, width: min(cellWidth, 45), height: 13)
                }
                let claude = DocksidePalette.rgb(0xD97757)
                assert(containsColor(claude, in: rendered, region: header(0), minimumAlpha: 0.9))
                let claudeMark = pixels(of: rendered, region: header(0), minimumAlpha: 0.04)
                // A seat with no feed color keeps the Claude mark; a seat with one wears that color on the same shape.
                assert(pixels(of: rendered, region: header(2), minimumAlpha: 0.04) == claudeMark,
                       "Uncolored Claude seat uses a different mark in \(stage), dark=\(dark)")
                let seatMark = pixels(of: rendered, region: header(1), minimumAlpha: 0.04)
                assert(seatMark.map(\.alphaComponent) == claudeMark.map(\.alphaComponent),
                       "Colored Claude seat changed the mark's shape in \(stage), dark=\(dark)")
                assert(containsColor(palette.provider(groups[1].provider), in: rendered, region: header(1), minimumAlpha: 0.9),
                       "Colored Claude seat lost its own icon color in \(stage), dark=\(dark)")
                assert(groups[1].barProvider == .claude, "Anthropic seat bars use Claude's color")
                let codex = pixels(of: rendered, region: header(3), minimumAlpha: 0.9)
                assert(codex.contains { $0.blueComponent - $0.redComponent > 0.3 })
                let antigravity = pixels(of: rendered, region: header(4), minimumAlpha: 0.9)
                assert(antigravity.contains { $0.greenComponent - $0.redComponent > 0.2 })
                assert(antigravity.contains { $0.redComponent - $0.greenComponent > 0.2 })
                assert(containsColor(palette.primary, in: rendered, region: header(5), minimumAlpha: 0.9))
                for index in 0..<5 {
                    let cell = header(index)
                    let top = NSRect(x: cell.minX, y: height - 4, width: cell.width, height: 4)
                    assert(pixels(of: rendered, region: top, minimumAlpha: 0.04).isEmpty,
                           "Provider mark is too high in \(stage), dark=\(dark), index=\(index)")
                    let lower = NSRect(x: cell.minX, y: cell.minY, width: cell.width, height: 2)
                    assert(!pixels(of: rendered, region: lower, minimumAlpha: 0.04).isEmpty,
                           "Provider mark did not reach the lower header in \(stage), dark=\(dark), index=\(index)")
                    let gap = NSRect(x: cell.minX, y: 32, width: cell.width, height: 1)
                    assert(pixels(of: rendered, region: gap, minimumAlpha: 0.04).isEmpty,
                           "Provider mark crowds the row below in \(stage), dark=\(dark), index=\(index)")
                }
                let spokenRows = (bubble.accessibilityValue() as? String ?? "").components(separatedBy: ". ")
                let expectedRows = ["Claude unavailable", "Team 5h 42% used", "Team 61% used",
                                    "Studio unavailable", "Codex unavailable", "Gemini unavailable", "Work unavailable"]
                assert(spokenRows.count == expectedRows.count && zip(spokenRows, expectedRows).allSatisfy { $0.hasPrefix($1) },
                       "VoiceOver account headers: \(spokenRows)")
            }
        }
        panel.stop()
    }

    /// Drawn compact stacks: one footprint per cell that a pair splits and a single window fills,
    /// with every pace tick one point past its stack and clear of its neighbor and the cell edges.
    @MainActor private static func checkCompactStacks(theme: DocksideTheme) {
        let now = Date()
        func live(_ label: String, _ provider: UsageReading.Provider, hours: Double, used: Double,
                  pace: Double) -> UsageReading {
            UsageReading(label: label, provider: provider, duration: hours * 3600, used: used,
                         resetsAt: now.addingTimeInterval(hours * 3600 * (1 - pace)), observedAt: now,
                         stateIsOK: true)
        }
        // Two paired accounts, one weekly-only and one five-hour-only.
        let readings = [
            live("Claude 5h", .claude, hours: 5, used: 64, pace: 0.3),
            live("Claude", .claude, hours: 168, used: 72, pace: 0.4),
            live("Work 5h", .feed(colorHex: nil), hours: 5, used: 88, pace: 0.5),
            live("Work", .feed(colorHex: nil), hours: 168, used: 41, pace: 0.65),
            live("Codex", .codex, hours: 168, used: 20, pace: 0.4),
            live("Gemini 5h", .gemini, hours: 5, used: 100, pace: 0.4)
        ]
        let groups = BubblePanel.groups(readings)
        assert(groups.map { ($0.fiveHour != nil ? 1 : 0) + ($0.weekly != nil ? 1 : 0) } == [2, 2, 1, 1])
        let view = UsageMetersView(frame: .zero)
        view.readings = readings
        view.now = now
        view.stage = .compact
        view.theme = theme
        for dark in [true, false] {
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let palette = DocksidePalette(dark: dark)
            for width: CGFloat in [194, 224] {
                view.frame = NSRect(x: 0, y: 0, width: width, height: 50)
                let layout = BubblePanel.compactMeterLayout(available: width, count: groups.count)!
                let stack = BubblePanel.compactStackLayout(meterWidth: layout.meterWidth)
                let image = render(view)
                let atOneX = render(view, scale: 1)
                let band = NSRect(x: 0, y: 3.5, width: width, height: 16)
                func ink(_ x: CGFloat, _ width: CGFloat) -> Bool {
                    let region = NSRect(x: x, y: band.minY, width: width, height: band.height)
                    return !pixels(of: image, region: region, minimumAlpha: 0.04).isEmpty
                }
                for (index, group) in groups.enumerated() {
                    let context = "\(theme) \(width)pt dark=\(dark) \(group.name)"
                    let cellX = layout.inset + CGFloat(index) * (layout.meterWidth + layout.gap)
                    let left = cellX + (layout.meterWidth - stack.span) / 2
                    let right = left + stack.span
                    assert(left == left.rounded(), "Stack off whole points: \(context)")
                    let pair = group.fiveHour != nil && group.weekly != nil
                    let bars: [(x: CGFloat, width: CGFloat, reading: UsageReading)] = pair
                        ? [(left, stack.fiveHour, group.fiveHour!), (left + stack.fiveHour + stack.gap, stack.weekly, group.weekly!)]
                        : [(left, stack.span, (group.weekly ?? group.fiveHour)!)]
                    assert(!ink(cellX, left - 1 - cellX) && !ink(right + 1, cellX + layout.meterWidth - right - 1),
                           "Stack or tick crowds the cell edge: \(context)")
                    if pair {
                        assert(!ink(left + stack.fiveHour + 1, stack.gap - 2), "Paired ticks collide: \(context)")
                    }
                    for bar in bars {
                        for edge in [bar.x - 1, bar.x + bar.width] {
                            let overhang = NSRect(x: edge, y: band.minY, width: 1, height: band.height)
                            assert(containsColor(palette.primary, in: image, region: overhang, minimumAlpha: 0.9),
                                   "Pace tick does not reach past the stack: \(context)")
                        }
                        let color = bar.reading.isFiveHour ? palette.fiveHour(group.provider) : palette.provider(group.provider)
                        let cap = DocksidePalette.mix(color, .white, 0.45)
                        let body = NSRect(x: bar.x + 1, y: band.minY, width: bar.width - 2, height: band.height)
                        assert(containsColor(cap, in: image, region: body, minimumAlpha: 0.9),
                               "Missing bright fill cap: \(context) \(bar.reading.label)")
                        for edge in [bar.x, bar.x + bar.width - 1] {
                            let side = NSRect(x: edge, y: 9, width: 1, height: 4)
                            assert(!pixels(of: atOneX, region: side, minimumAlpha: 0.18).isEmpty,
                                   "Capsule narrower than its footprint: \(context)")
                        }
                        for y in stride(from: 6.0, through: 16.0, by: 1.0 / 3.0) {
                            let row = NSRect(x: bar.x + bar.width / 2 - 0.5, y: y, width: 1, height: 1.0 / 3.0)
                            assert(pixels(of: image, region: row, minimumAlpha: 0.18).count == pixels(of: image, region: row, minimumAlpha: 0).count,
                                   "Capsule has a break: \(context)")
                        }
                    }
                }
            }
        }
    }

    @MainActor private static func checkBankedResetCount(theme: DocksideTheme) {
        let resets = try! JSONDecoder().decode([BankedReset].self, from: Data("""
        [{"kind":"full","title":"Full reset","expiresAt":"2099-12-12T20:00:00Z"},
         {"kind":"full","title":"Full reset","expiresAt":"2099-12-25T20:00:00Z"}]
        """.utf8))
        let now = UsageDate.parse("2099-12-04T20:00:00Z")!
        func readings(_ bankedResets: [BankedReset]?, name: String = "Codex") -> [UsageReading] {
            let provider: UsageReading.Provider = name == "Codex" ? .codex : .feed(colorHex: nil)
            return [UsageReading(label: "\(name) 5h", provider: provider, duration: 5 * 3600, used: 42,
                          resetsAt: now.addingTimeInterval(3 * 3600), observedAt: now,
                          stateIsOK: true, account: "feed:\(name)", bankedResets: bankedResets),
             UsageReading(label: name, provider: provider, duration: 7 * 86400, used: 61,
                          resetsAt: now.addingTimeInterval(5 * 86400), observedAt: now,
                          stateIsOK: true, account: "feed:\(name)", isWeekly: true, bankedResets: bankedResets)]
        }
        let view = UsageMetersView(frame: .zero)
        view.now = now
        view.theme = theme
        for dark in [true, false] {
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let color = DocksidePalette(dark: dark).resetText
            for height: CGFloat in [48, 50, 58] {
                let layout = BubblePanel.normalLayout(height: height, count: 1)
                let s = BubblePanel.scale(height)
                view.frame = NSRect(x: 0, y: 0, width: layout.width, height: height)
                view.readings = readings(nil)
                let plain = render(view)
                view.readings = readings(resets)
                let withCount = render(view)
                let icon = BubblePanel.AccountIcon.images[.codex]!
                let nameWidth = ceil(13 * s * icon.size.width / icon.size.height)
                let font = NSFont.systemFont(ofSize: 9.5 * s, weight: .medium)
                let timerWidth = ceil(textSize("3h · 5d", font: font).width)
                let left = layout.inset + nameWidth + 2 * s
                let right = layout.inset + layout.columnWidth - timerWidth - 2 * s
                let bottom = 35.5 * s
                let countBand = NSRect(x: left, y: bottom, width: right - left, height: height - bottom)
                assert(pixels(of: plain, region: countBand, minimumAlpha: 0.04).isEmpty)
                assert(containsColor(color, in: withCount, region: countBand, minimumAlpha: 0.9),
                       "Reset count missing in \(theme) at \(height)pt, dark=\(dark)")
                let expected = ResetCountCheckView(frame: view.bounds)
                expected.origin = NSPoint(x: layout.inset + nameWidth + 4 * s, y: bottom)
                expected.scale = s
                expected.color = color
                let glyph = CTLineCreateWithAttributedString(NSAttributedString(string: "↻", attributes: [.font: expected.font]))
                let runs = CTLineGetGlyphRuns(glyph) as! [CTRun]
                var glyphID: CGGlyph = 0
                assert(runs.count == 1 && CTRunGetGlyphCount(runs[0]) == 1)
                CTRunGetGlyphs(runs[0], CFRange(location: 0, length: 1), &glyphID)
                assert(glyphID != 0, "Reset symbol missing from the font in \(theme)")
                assert(pixels(of: withCount, region: countBand, minimumAlpha: 0.04)
                       == pixels(of: expected, region: countBand, minimumAlpha: 0.04),
                       "Expected ↻2 in \(theme) at \(height)pt, dark=\(dark)")
                let unchanged = [NSRect(x: 0, y: 0, width: layout.width, height: bottom),
                                 NSRect(x: 0, y: bottom, width: left, height: height - bottom),
                                 NSRect(x: right, y: bottom, width: layout.width - right, height: height - bottom)]
                for region in unchanged {
                    assert(pixels(of: plain, region: region, minimumAlpha: 0.04)
                           == pixels(of: withCount, region: region, minimumAlpha: 0.04), "Reset count overlapped usage ink")
                }
            }
        }
        let panel = BubblePanel()
        panel.setTheme(theme)
        let bubble = panel.checkBubble
        let meters = bubble.checkMeters
        meters.now = now
        let hover = panel.checkHover
        let hoverRows = (hover.contentView as! HoverCardView).checkRows
        let withResets = readings(resets)
        let withoutResets = readings(nil)
        let baseHeight = hover.size(for: withoutResets, at: now).height
        assert(hover.size(for: withResets, at: resets[0].expiresAt).height == baseHeight + 16)
        assert(hover.size(for: withResets, at: resets[1].expiresAt).height == baseHeight)
        let dates = resets.map { $0.expiresAt.formatted(.dateTime.month(.abbreviated).day()) }
        let spokenDates = dates.formatted(.list(type: .and))
        let normalWidth = BubblePanel.normalMinimum(height: 50, count: 1)
        for (stage, width, name): (DockStage, CGFloat, String) in [
            (.normal, normalWidth, "Codex"), (.normal, normalWidth, "Codex Production Account"),
            (.compact, 100, "Codex"), (.pinchedPlus, 67, "Codex"), (.pinched, 48, "Codex"), (.micro, 24, "Codex")
        ] {
            bubble.setStage(stage)
            meters.frame = NSRect(x: 0, y: 0, width: width, height: 50)
            panel.update(readings(nil, name: name))
            let plain = pixels(of: meters, minimumAlpha: 0.04)
            let plainValue = bubble.accessibilityValue() as! String
            let stagedReadings = readings(resets, name: name)
            panel.update(stagedReadings)
            let context = "\(theme) \(stage) \(name)"
            if stage != .normal {
                assert(!plain.isEmpty && pixels(of: meters, minimumAlpha: 0.04) == plain,
                       "Reset count changed a compact bubble: \(context)")
            } else if name != "Codex" {
                let layout = BubblePanel.normalLayout(height: 50, count: 1)
                let expected = ResetCountCheckView(frame: meters.bounds)
                expected.color = meters.docksidePalette.resetText
                let timerWidth = ceil(textSize("3h · 5d", font: expected.font).width)
                let countWidth = ceil(textSize("↻2", font: expected.font).width)
                let right = layout.inset + layout.columnWidth - timerWidth - 4
                expected.origin = NSPoint(x: right - countWidth, y: 35.5)
                let countBand = NSRect(x: right - countWidth, y: 35.5, width: countWidth, height: 14.5)
                let expectedInk = pixels(of: expected, region: countBand, minimumAlpha: 0.04)
                assert(!expectedInk.isEmpty && pixels(of: meters, region: countBand, minimumAlpha: 0.04) == expectedInk,
                       "Long account name displaced the reset count: \(context)")
            }
            assert(bubble.accessibilityValue() as? String == "\(plainValue). \(name): 2 banked resets, expiring \(spokenDates)",
                   "Missing or duplicate reset accessibility summary: \(context)")

            let size = hover.size(for: stagedReadings, at: now)
            assert(size.height == baseHeight + 32, "Hover did not reserve both expiry lines: \(context)")
            hoverRows.frame = NSRect(origin: .zero, size: size)
            let badgedHover = render(hoverRows)
            let expected = ResetExpiryCheckView(frame: hoverRows.bounds)
            expected.dates = dates
            expected.ink = hoverRows.docksidePalette.secondary
            let expectedHover = render(expected)
            for y: CGFloat in [12, 28] {
                let line = NSRect(x: 24, y: y, width: size.width - 36, height: 16)
                let expectedInk = pixels(of: expectedHover, region: line, minimumAlpha: 0.04)
                assert(!expectedInk.isEmpty && pixels(of: badgedHover, region: line, minimumAlpha: 0.04) == expectedInk,
                       "Unexpected reset expiry line: \(context), y=\(y)")
            }
        }
        panel.update(readings([resets[0]]))
        assert((bubble.accessibilityValue() as? String)?.hasSuffix("Codex: 1 banked reset, expiring \(dates[0])") == true)
        panel.stop()
    }

    @MainActor private static func checkCockpit(theme: DocksideTheme) {
        let view = SystemStatsView(frame: .zero)
        view.setTheme(theme)
        view.setTemperatureUnit(.fahrenheit)
        let now = Date()
        let gib: UInt64 = 1 << 30
        var reading = SystemStatsReading(cpuPercent: 42, gpuPercent: 68, memoryPercent: 18.5 / 24 * 100,
                                         temperatureCelsius: 52, swapUsedBytes: 0, physicalMemoryBytes: 24 * gib,
                                         memoryUsedBytes: 37 * gib / 2, compressedBytes: 6 * gib,
                                         swapWriteBytesPerSec: 0, swapReadBytesPerSec: 0,
                                         memoryPressureLevel: .normal, sampledAt: now)
        for dark in [true, false] {
            let palette = DocksidePalette(dark: dark)
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for height: CGFloat in [48, 50, 58] {
                let s = height / 50
                for stage in [DockStage.normal, .compact] {
                    let compact = stage == .compact
                    let width = view.width(for: height, compact: compact)
                    let context = "\(theme) \(stage) \(height)pt \(dark ? "dark" : "light")"
                    view.frame = NSRect(x: 0, y: 0, width: width, height: height)
                    view.setStage(stage, location: nil)
                    view.visibilityChanged(reset: true)
                    view.update(reading)
                    let cpuX: CGFloat = compact ? 10 : 12
                    let cpuWidth: CGFloat = compact ? 45 : 58
                    let tempX: CGFloat = compact ? 235 : 304
                    let tempWidth: CGFloat = compact ? 45 : 56
                    let ramX: CGFloat = compact ? 120 : 164
                    let ramWidth: CGFloat = compact ? 105 : 122
                    let dividerX = (cpuX + cpuWidth + (compact ? 5 : 9)) * s
                    let divider = NSRect(x: dividerX - 0.2, y: 25 * s, width: 0.4, height: s)
                    let cpu = NSRect(x: cpuX * s, y: 15 * s, width: cpuWidth * s, height: 30 * s)
                    let ram = NSRect(x: ramX * s, y: 16 * s, width: ramWidth * s, height: 29 * s)
                    let tempBar = NSRect(x: tempX * s, y: 20 * s, width: tempWidth * s, height: 7 * s)
                    let tempLabel = NSRect(x: tempX * s, y: 3 * s, width: tempWidth * s, height: 11 * s)
                    let tempReadout = NSRect(x: tempX * s, y: 30 * s, width: tempWidth * s, height: 16.5 * s)

                    let image = render(view)
                    func has(_ color: NSColor, _ rect: NSRect, alpha: CGFloat = 0.9) -> Bool {
                        containsColor(color, in: image, region: rect, minimumAlpha: alpha)
                    }
                    assert(has(palette.border, divider, alpha: 0.04), "Missing divider: \(context)")
                    assert(has(palette.cpu, cpu), "Missing CPU fill: \(context)")
                    assert(has(palette.memory(.packing), ram), "Missing green RAM liquid: \(context)")
                    assert(has(palette.ramCompressed, ram), "Missing packing hatch: \(context)")
                    assert(has(palette.thermal(52), tempBar), "Missing thermal color: \(context)")
                    assert(!pixels(of: image, region: tempLabel, minimumAlpha: 0.5).isEmpty, "Missing TEMP label: \(context)")
                    assert(!pixels(of: image, region: tempReadout, minimumAlpha: 0.5).isEmpty, "Missing TEMP value: \(context)")
                    assert((view.accessibilityValue() as? String)?.contains("PACKING, SSD IDLE") == true)

                    // A prior 54% CPU sample puts the peak tick on the ghost portion of the ring or rail.
                    var spike = reading
                    spike.sampledAt = now.addingTimeInterval(1)
                    spike.cpuPercent = 54
                    spike.gpuPercent = 84
                    view.update(spike)
                    var current = reading
                    current.sampledAt = now.addingTimeInterval(2)
                    view.update(current)
                    let marker: NSRect
                    if theme == .material {
                        marker = NSRect(x: cpu.minX + cpu.width * 0.54 - 1.2 * s, y: 26 * s,
                                        width: 2.4 * s, height: 1.4 * s)
                    } else {
                        let radius = min((cpu.width - 3) / 2, height / 2 - 3 * s) - 1.8 * s
                        let angle = (-95 - (0.54 - 0.5) * 340) * Double.pi / 180
                        let x = cpu.midX + radius * cos(angle)
                        let y = height / 2 + radius * sin(angle)
                        marker = NSRect(x: x - 0.8 * s, y: y - 0.8 * s, width: 1.6 * s, height: 1.6 * s)
                    }
                    let withPeak = render(view)
                    let tick = palette.primary
                    assert(containsColor(tick, in: withPeak, region: marker, minimumAlpha: 0.7),
                           "Missing CPU peak marker: \(context)")
                    assert(!has(tick, marker, alpha: 0.7), "Peak marker present without prior spike: \(context)")
                    assert(view.peakPercent(for: .gpu) == 84)
                    let topEdge = NSRect(x: cpu.minX, y: height - 1, width: cpu.width, height: 1)
                    assert(pixels(of: withPeak, region: topEdge, minimumAlpha: 0.05).isEmpty, "Gauge touches the top edge: \(context)")
                }
            }

            for (stage, width): (DockStage, CGFloat) in [(.pinchedPlus, 86), (.pinched, 58), (.pinchedStatsOnly, 48), (.micro, 24)] {
                view.frame = NSRect(x: 0, y: 0, width: width, height: 50)
                view.setStage(stage, location: nil)
                reading.swapWriteBytesPerSec = 64_000_000
                view.update(reading)
                assert(containsColor(palette.memory(.flooded), in: view), "\(theme) \(stage) lost active memory color")
                reading.swapWriteBytesPerSec = 0
                view.update(reading)
                assert(containsColor(palette.memory(.packing), in: view), "\(theme) \(stage) lost packing color")
            }
        }
    }

    @MainActor private static func checkUtilizationLoad(theme: DocksideTheme) {
        let view = SystemStatsView(frame: NSRect(x: 0, y: 0, width: 290, height: 50))
        view.setStage(.compact, location: nil)
        view.setTheme(theme)
        for dark in [true, false] {
            let palette = DocksidePalette(dark: dark)
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let expected: [(Double, NSColor, NSColor)] = [
                (50, palette.cpu, palette.gpu), (79.9, palette.cpu, palette.gpu),
                (80, palette.memory(.full), palette.memory(.full)),
                (91.9, palette.memory(.full), palette.memory(.full)),
                (92, palette.memory(.spilling), palette.memory(.spilling)),
                (99.49, palette.memory(.spilling), palette.memory(.spilling)),
                (99.5, palette.memory(.flooded), palette.memory(.flooded)),
                (100, palette.memory(.flooded), palette.memory(.flooded))
            ]
            for (load, cpu, gpu) in expected {
                view.visibilityChanged(reset: true)
                view.update(SystemStatsReading(cpuPercent: load, gpuPercent: load))
                let image = render(view, scale: 1)
                for (x, color): (CGFloat, NSColor) in [(10, cpu), (65, gpu)] {
                    let context = "\(theme) dark=\(dark) load=\(load) x=\(x)"
                    let region = theme == .material
                        ? NSRect(x: x, y: 20, width: 21, height: 7)
                        : NSRect(x: x + 40, y: 22, width: 5, height: 6)
                    assert(containsColor(color, in: image, region: region, minimumAlpha: 0.9),
                           "Wrong utilization color: \(context)")
                    guard theme != .material, load == 50 else { continue }
                    let left = NSRect(x: x, y: 22, width: 5, height: 6)
                    assert(containsColor(color, in: image, region: left, minimumAlpha: 0.18)
                           && !containsColor(color, in: image, region: left, minimumAlpha: 0.9),
                           "50% must fill only the right half: \(context)")
                    for y: CGFloat in [3, 44] {
                        let gap = NSRect(x: x + 22, y: y, width: 1, height: 3)
                        let besideGap = NSRect(x: x + 25, y: y, width: 3, height: 4)
                        assert(pixels(of: image, region: gap, minimumAlpha: 0.5).isEmpty
                               && containsColor(color, in: image, region: besideGap, minimumAlpha: 0.65),
                               "Missing centered split at y=\(y): \(context)")
                    }
                    let label = NSRect(x: x + 13, y: 26, width: 19, height: 8)
                    let value = NSRect(x: x + 10, y: 14, width: 25, height: 11)
                    let caption = NSRect(x: x + 13, y: 7, width: 19, height: 6)
                    assert(containsColor(palette.secondary, in: image, region: label, minimumAlpha: 0.65)
                           && containsColor(palette.primary, in: image, region: value, minimumAlpha: 0.8)
                           && !containsColor(palette.secondary, in: image, region: caption, minimumAlpha: 0.65),
                           "Utilization text should be stacked inside the ring: \(context)")
                }
            }
            if theme != .material {
                let center = NSRect(x: 20, y: 13, width: 25, height: 24)
                let rightOrbit = NSRect(x: 50, y: 17, width: 5, height: 12)
                let outerGlow = NSRect(x: 54.25, y: 24, width: 1.5, height: 2)
                let steady = render(view)
                view.startCheckComet()
                let moving = render(view)
                view.visibilityChanged(reset: true)
                assert(containsColor(palette.memory(.flooded), in: steady, region: outerGlow, minimumAlpha: 0.35),
                       "Full load should glow before comet engagement")
                assert(!containsColor(.white, in: steady, region: rightOrbit, minimumAlpha: 0.9)
                       && containsColor(.white, in: moving, region: rightOrbit, minimumAlpha: 0.9),
                       "The pinned comet should draw a white-hot head")
                assert(pixels(of: steady, region: center, minimumAlpha: 0)
                       == pixels(of: moving, region: center, minimumAlpha: 0),
                       "The pinned comet should leave the 100 readout and label steady")
            }
        }
    }

    @MainActor private static func render(_ view: NSView, scale: Int = 3) -> NSBitmapImageRep {
        let size = view.bounds.size
        let width = Int(size.width.rounded(.up))
        let height = Int(size.height.rounded(.up))
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        image.size = NSSize(width: width, height: height)
        let context = NSGraphicsContext(bitmapImageRep: image)!
        view.displayIgnoringOpacity(view.bounds, in: context)
        return image
    }

    /// Pixels of a rendered view inside a rect given in view points, y up.
    @MainActor private static func pixels(of view: NSView, region: NSRect? = nil, minimumAlpha: CGFloat = 0.9) -> [NSColor] {
        pixels(of: render(view), region: region ?? view.bounds, minimumAlpha: minimumAlpha)
    }

    private static func pixels(of image: NSBitmapImageRep, region rect: NSRect, minimumAlpha: CGFloat) -> [NSColor] {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let x0 = max(0, Int((rect.minX * scale).rounded(.down))), x1 = min(image.pixelsWide, Int((rect.maxX * scale).rounded(.up)))
        let top = image.size.height
        let y0 = max(0, Int(((top - rect.maxY) * scale).rounded(.down))), y1 = min(image.pixelsHigh, Int(((top - rect.minY) * scale).rounded(.up)))
        var result: [NSColor] = []
        for y in y0..<max(y0, y1) {
            for x in x0..<max(x0, x1) {
                guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      pixel.alphaComponent >= minimumAlpha else { continue }
                result.append(pixel)
            }
        }
        return result
    }

    @MainActor private static func hasInk(_ view: NSView, _ region: NSRect) -> Bool {
        !pixels(of: view, region: region, minimumAlpha: 0.04).isEmpty
    }

    @MainActor private static func containsColor(_ expected: NSColor, in view: NSView, region: NSRect? = nil,
                                                 minimumAlpha: CGFloat = 0.9) -> Bool {
        containsColor(expected, in: render(view), region: region ?? view.bounds, minimumAlpha: minimumAlpha)
    }

    private static func containsColor(_ expected: NSColor, in image: NSBitmapImageRep, region: NSRect,
                                      minimumAlpha: CGFloat) -> Bool {
        let target = expected.usingColorSpace(.sRGB)!
        return pixels(of: image, region: region, minimumAlpha: minimumAlpha).contains { pixel in
            abs(pixel.redComponent - target.redComponent) < 0.025
                && abs(pixel.greenComponent - target.greenComponent) < 0.025
                && abs(pixel.blueComponent - target.blueComponent) < 0.025
        }
    }
}

private final class HeroTextCheckView: NSView {
    let font = fittedMeterFont("100%", width: 38, size: 14, weight: .bold)

    override func draw(_ dirtyRect: NSRect) {
        drawText("100%", in: NSRect(x: 0, y: 25, width: 48, height: 17), font: font,
                 color: DocksidePalette(dark: true).fiveHour(.claude), alignment: .center)
    }
}

private final class ResetCountCheckView: NSView {
    var origin = NSPoint.zero
    var scale: CGFloat = 1
    var color = NSColor.clear
    var font: NSFont { .systemFont(ofSize: 9.5 * scale, weight: .medium) }

    override func draw(_ dirtyRect: NSRect) {
        let title = "↻2"
        let nameFont = NSFont.systemFont(ofSize: 11.5 * scale, weight: .semibold)
        let height = 12.5 * scale - (nameFont.ascender - font.ascender)
        let width = ceil(textSize(title, font: font).width)
        drawText(title, in: NSRect(origin: origin, size: NSSize(width: width, height: height)), font: font,
                 color: color)
    }
}

private final class ResetExpiryCheckView: NSView {
    var dates: [String] = []
    var ink = NSColor.clear

    override func draw(_ dirtyRect: NSRect) {
        for (index, date) in dates.enumerated() {
            let y = 12 + 16 * CGFloat(dates.count - 1 - index)
            drawText("Full reset · expires \(date)", in: NSRect(x: 24, y: y, width: bounds.width - 36, height: 16),
                     font: .systemFont(ofSize: 11), color: ink)
        }
    }
}

private final class AlignmentCheckView: NSView {
    var alignment = NSTextAlignment.left

    override func draw(_ dirtyRect: NSRect) {
        drawText("TEST", in: bounds, font: .boldSystemFont(ofSize: 14), color: .black, alignment: alignment)
    }
}
SWIFT

source_files=()
for source in "$repo_root"/Sources/Dockside/*.swift; do
    case "$source" in
        */Usage.swift|*/BubblePanel.swift|*/SystemStatsView.swift|*/main.swift) continue ;;
    esac
    source_files+=("$source")
done

swiftc -module-cache-path "$temp_dir/modules" -parse-as-library "$temp_dir/BubblePanelCheck.swift" "${source_files[@]}" -o "$temp_dir/check"
cp -R "$repo_root/Sources/Dockside/AccountIcons" "$temp_dir/"
"$temp_dir/check"
