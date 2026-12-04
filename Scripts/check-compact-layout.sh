#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT

cat "$repo_root/Sources/Dockside/BubblePanel.swift" > "$temp_dir/BubblePanelCheck.swift"
cat >> "$temp_dir/BubblePanelCheck.swift" <<'SWIFT'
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
            [(48, 104, 12.5, 10.5, 472.5), (50, 106, 13, 11, 483), (58, 122, 15, 13, 557)] {
            let layout = BubblePanel.normalLayout(height: height, count: 4)
            assert(layout.columnWidth == column && layout.inset == inset && layout.gap == gap && layout.width == total,
                   "\(height)pt: \(layout)")
            let s = BubblePanel.scale(height)
            let bar = (62 * s).rounded(), toPercent = (5 * s).rounded()
            let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5 * s, weight: .bold)
            assert(ceil(textSize("100%", font: percentFont).width) <= layout.columnWidth - bar - toPercent,
                   "\(height)pt percent column must fit 100% at full size")
        }
        let normal = BubblePanel.normalMinimum(height: 58, count: groups.count)
        assert(normal == 557)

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
        // At 2x, 50.26pt becomes 50.5pt and needs 487pt for the full normal layout.
        for (available, stage, width): (CGFloat, DockStage, CGFloat) in [(483, .compact, 224), (487, .normal, 487)] {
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
            // One proportional width in every theme: 5.40x normal, 4.50x compact.
            assert(abs(statsView.width(for: 50, compact: false) - 270) < 0.001)
            assert(abs(statsView.width(for: 58, compact: false) - 313.2) < 0.001)
            assert(abs(statsView.width(for: 50, compact: true) - 225) < 0.001)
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
            for (stage, width): (DockStage, CGFloat) in [(.normal, statsView.width(for: 58, compact: false)),
                                                         (.pinched, 58), (.micro, 24)] {
                statsView.frame = NSRect(x: 0, y: 0, width: width, height: 58)
                statsView.setStage(stage, location: nil)
                var sample = SystemStatsReading(memoryPercent: 91, temperatureCelsius: 51.7,
                                                swapUsedBytes: 16 * (1 << 30), physicalMemoryBytes: 16 * (1 << 30),
                                                memoryUsedBytes: 15 * (1 << 30), compressedBytes: 4 * (1 << 30),
                                                swapWriteBytesPerSec: 0, temperatureSensorCount: 7)
                let palette = DocksidePalette(dark: true)
                statsView.update(sample)
                assert(containsColor(palette.swap(.cold), in: statsView), "\(theme) \(stage) lost cold swap")
                sample.swapWriteBytesPerSec = 64_000_000
                statsView.update(sample)
                assert(containsColor(palette.swap(.grinding), in: statsView), "\(theme) \(stage) lost active swap")
            }
        }
        // The cockpit, rendered: colors and no flat white in the thermal bar.
        for theme in DocksideTheme.allCases {
            for dark in [true, false] {
                let palette = DocksidePalette(dark: dark)
                let view = SystemStatsView(frame: .zero)
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                view.setTheme(theme)
                view.setTemperatureUnit(.fahrenheit)
                view.frame = NSRect(x: 0, y: 0, width: view.width(for: 50, compact: false), height: 50)
                view.setStage(.normal, location: nil)
                let gib: UInt64 = 1 << 30
                view.update(SystemStatsReading(cpuPercent: 42, gpuPercent: 63, memoryPercent: 78,
                                               temperatureCelsius: 52, swapUsedBytes: 14 * gib,
                                               physicalMemoryBytes: 40 * gib, memoryUsedBytes: 31 * gib,
                                               compressedBytes: UInt64(11.7 * Double(gib)),
                                               swapWriteBytesPerSec: 0, memoryPressureLevel: .normal))
                let name = "\(theme) \(dark ? "dark" : "light")"
                let width = view.bounds.width
                let cpu = NSRect(x: 0, y: 0, width: width * 0.215, height: 50)
                let gpu = NSRect(x: width * 0.215, y: 0, width: width * 0.215, height: 50)
                let ram = NSRect(x: width * 0.430, y: 0, width: width * 0.355, height: 50)
                let temp = NSRect(x: width * 0.785, y: 0, width: width * 0.215, height: 50)
                assert(abs(cpu.width - 58) < 0.2 && abs(ram.width - 96) < 0.2 && abs(temp.width - 58) < 0.2)
                assert(containsColor(palette.cpu, in: view, region: cpu), "\(name) lost CPU cyan-teal")
                assert(containsColor(palette.gpu, in: view, region: gpu), "\(name) lost GPU cobalt")
                assert(containsColor(palette.ramPhysical, in: view, region: ram), "\(name) lost RAM coral")
                assert(containsColor(palette.ramCompressed, in: view, region: ram), "\(name) lost compressed violet")
                assert(containsColor(palette.swap(.cold), in: view, region: ram), "\(name) lost parked indigo swap")
                assert(containsColor(palette.thermal(52), in: view, region: temp), "\(name) lost the 52C thermal color")
                // Lit temperature pixels are never white or gray: the bar is always colored.
                for pixel in pixels(of: view, region: NSRect(x: temp.minX, y: 19, width: temp.width, height: 8)) {
                    let spread = max(pixel.redComponent, pixel.greenComponent, pixel.blueComponent)
                        - min(pixel.redComponent, pixel.greenComponent, pixel.blueComponent)
                    assert(spread > 0.12, "\(name) TEMP bar drew a neutral pixel")
                }
                assert(hasInk(view, NSRect(x: temp.minX, y: 3.5, width: temp.width, height: 13)), "\(name) TEMP label missing")
                assert(hasInk(view, NSRect(x: temp.minX, y: 30, width: temp.width, height: 16.5)), "\(name) TEMP readout missing")
                assert(hasInk(view, NSRect(x: ram.minX, y: 4, width: ram.width, height: 12)), "\(name) RAM pill missing")
                assert((view.accessibilityValue() as? String)?.contains("COMP · 11.7G comp") == true)
            }
            checkCockpitBands(theme: theme)
        }
        // All four rail sizes reach 96% at 97C and retain the colored track without a sensor.
        do {
            let view = SystemStatsView(frame: .zero)
            view.appearance = NSAppearance(named: .darkAqua)
            let palette = DocksidePalette(dark: true)
            for stage in [DockStage.normal, .compact, .pinched, .micro] {
                let width: CGFloat = switch stage {
                case .pinched: 58
                case .micro: 24
                default: view.width(for: 50, compact: stage == .compact)
                }
                view.frame = NSRect(x: 0, y: 0, width: width, height: 50)
                view.setStage(stage, location: nil)
                let vertical = stage == .pinched
                let rail: NSRect = switch stage {
                case .pinched: NSRect(x: width * 0.875 - 1.5, y: 8, width: 3, height: 24)
                case .micro: NSRect(x: 6, y: 13.5, width: 12, height: 2)
                default: NSRect(x: width * 0.785 + 4, y: 21, width: width * 0.215 - 8, height: 4)
                }
                func sample(_ fraction: CGFloat) -> NSRect {
                    let x = vertical ? rail.midX : rail.minX + rail.width * fraction
                    let y = vertical ? rail.minY + rail.height * fraction : rail.midY
                    return NSRect(x: x - 0.1, y: y - 0.1, width: 0.2, height: 0.2)
                }
                view.update(SystemStatsReading(temperatureCelsius: 97))
                assert(containsColor(palette.thermal(97), in: view, region: sample(0.91)), "\(stage) TEMP underfilled at 97C")
                assert(!containsColor(palette.thermal(97), in: view, region: sample(0.99)),
                       "\(stage) TEMP reached full scale at 97C")
                view.update(SystemStatsReading())
                let ghost = palette.ghost(palette.thermal(62.5))
                assert(containsColor(ghost, in: view, region: sample(0.5), minimumAlpha: 0.12),
                       "\(stage) TEMP lost its thermal ghost track without a sensor")
            }
        }
        // The wall divider is a primary-colored line across the bay, above and below its pipeline.
        do {
            let view = SystemStatsView(frame: NSRect(x: 0, y: 0, width: 270, height: 50))
            view.appearance = NSAppearance(named: .darkAqua)
            view.setTheme(.ticks)
            view.setStage(.normal, location: nil)
            view.update(SystemStatsReading(memoryPercent: 40, physicalMemoryBytes: 40 << 30,
                                           memoryUsedBytes: 16 << 30, swapWriteBytesPerSec: 0))
            let wallX = 270 * 0.430 + (270 * 0.355 - 8) * MemoryGauge.wall + 4
            assert(hasInk(view, NSRect(x: wallX - 0.7, y: 17.75, width: 1.4, height: 1)), "wall misses its lower overhang")
            assert(hasInk(view, NSRect(x: wallX - 0.7, y: 27.25, width: 1.4, height: 1)), "wall misses its upper overhang")
        }

        statsView.setTemperatureUnit(.fahrenheit)
        assert((statsView.accessibilityValue() as? String)?.contains("125 degrees Fahrenheit") == true)
        statsView.setTemperatureUnit(.celsius)
        assert((statsView.accessibilityValue() as? String)?.contains("52 degrees Celsius") == true)

        let gibibyte: UInt64 = 1 << 30
        var compressed = SystemStatsReading(cpuPercent: 42, memoryPercent: 91, temperatureCelsius: 52,
                                            physicalMemoryBytes: 40 * gibibyte, memoryUsedBytes: 36 * gibibyte,
                                            compressedBytes: UInt64(11.7 * Double(gibibyte)),
                                            swapWriteBytesPerSec: 0, memoryPressureLevel: .warning)
        statsView.update(compressed)
        let stats = statsView.accessibilityValue() as? String
        assert(stats?.contains("DRAG · 11.7G comp") == true)
        statsView.visibilityChanged(reset: true)
        statsView.setTemperatureUnit(.fahrenheit)
        assert((statsView.accessibilityValue() as? String)?.contains("CPU 42 percent") == true)
        compressed.compressedBytes = 7 * gibibyte
        statsView.update(compressed)
        assert((statsView.accessibilityValue() as? String)?.contains("DRAG · 4.0G free") == true)
        compressed.memoryPressureLevel = .critical
        compressed.compressedBytes = 8 * gibibyte
        statsView.update(compressed)
        assert((statsView.accessibilityValue() as? String)?.contains("HIGH · 8.0G comp") == true)
        compressed.swapWriteBytesPerSec = 5_000_000
        statsView.update(compressed)
        assert((statsView.accessibilityValue() as? String)?.contains("HIGH · 5.0 MB/s") == true)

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
        print("Dock ladders with and without desktop, four grouped accounts at 48/50/58pt, compact and pinched cells, never above the Dock, hysteresis, backing pixels, hover clamping, glass corners, cockpit colors and disjoint bands, RAM colors and captions, retained stats and text alignment passed")
    }

    @MainActor private static func checkCockpitBands(theme: DocksideTheme) {
        let view = SystemStatsView(frame: .zero)
        view.appearance = NSAppearance(named: .darkAqua)
        view.setTheme(theme)
        view.setTemperatureUnit(.fahrenheit)
        view.update(SystemStatsReading(cpuPercent: 100, gpuPercent: 100, memoryPercent: 78,
                                       temperatureCelsius: 88, swapUsedBytes: 14 << 30,
                                       physicalMemoryBytes: 40 << 30, memoryUsedBytes: 31 << 30,
                                       swapWriteBytesPerSec: 0))
        let edges: [CGFloat] = [0, 0.215, 0.430, 0.785, 1]
        for height: CGFloat in [48, 50, 58] {
            let s = height / 50
            for stage in [DockStage.normal, .compact] {
                let width = view.width(for: height, compact: stage == .compact)
                view.frame = NSRect(x: 0, y: 0, width: width, height: height)
                view.setStage(stage, location: nil)
                let image = render(view)
                for index in 0..<4 {
                    let cell = NSRect(x: edges[index] * width, y: 0,
                                      width: (edges[index + 1] - edges[index]) * width, height: height)
                    let arch = index < 2 && theme != .material
                    let context = "\(height)pt \(theme) \(stage) cell \(index)"
                    func ink(_ y: CGFloat, _ h: CGFloat) -> [NSColor] {
                        pixels(of: image, region: NSRect(x: cell.minX + 2, y: y * s, width: cell.width - 4,
                                                        height: h * s), minimumAlpha: 0.04)
                    }
                    assert(!ink(3.5, 13).isEmpty && !ink(19, 8).isEmpty && !ink(30, 16.5).isEmpty, context)
                    if !arch {
                        let ram = index == 2
                        // Leave a raster pixel between the sample and either antialiased edge.
                        assert(ink(16.85, ram ? 0.25 : 1.7).isEmpty, "Lower band overlap: \(context)")
                        assert(ink(ram ? 28.85 : 27.4, ram ? 0.8 : 2.2).isEmpty, "Upper band overlap: \(context)")
                    } else {
                        assert(ink(16.65, 0.12).isEmpty, "Arch collided with its label: \(context)")
                        assert(ink(47.5, 2.5).isEmpty, "Arch reached the top edge: \(context)")
                    }
                    if height == 50, stage == .normal {
                        let palette = DocksidePalette(dark: true)
                        let reference = StatsTextCheckView(frame: view.bounds)
                        reference.color = palette.secondary
                        reference.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
                        reference.text = ["CPU", "GPU", "RAM", "TEMP"][index]
                        reference.alignment = index < 2 ? .center : .left
                        reference.line = NSRect(x: cell.minX + (index < 2 ? 0 : 4), y: 3.5,
                                                width: cell.width - (index < 2 ? 0 : 8), height: 13)
                        let labelRegion = reference.line.insetBy(dx: index < 2 ? 2 : 0, dy: 0)
                        let labelInk = pixels(of: reference, region: labelRegion, minimumAlpha: 0.04)
                        assert(!labelInk.isEmpty && pixels(of: image, region: labelRegion, minimumAlpha: 0.04) == labelInk,
                               "Expected a 10pt label: \(context)")
                        if arch {
                            // The worst-case string must fit inside the arch, including the pixel corners.
                            let inner: CGFloat = 27 - 4.8 - (theme == .pixel ? 0.75 : 0)
                            let chord = 2 * sqrt(inner * inner - 11 * 11) - 1
                            reference.font = fittedMeterFont("100%", width: chord, size: 12.5, weight: .bold)
                            assert(reference.font.pointSize >= 11, "Small arch readout: \(reference.font.pointSize)pt")
                            reference.color = palette.primary
                            reference.text = "100%"
                            reference.line = NSRect(x: cell.midX - chord / 2, y: 17, width: chord, height: 15.5)
                            let readout = pixels(of: reference, region: reference.line, minimumAlpha: 0.9)
                            let actual = pixels(of: image, region: reference.line, minimumAlpha: 0.9).filter {
                                DocksidePalette.luminance($0) > 0.79
                            }
                            assert(!readout.isEmpty && actual == readout, "Incomplete arch readout: \(context)")
                        }
                    }
                }
            }
        }
    }

    @MainActor private static func render(_ view: NSView) -> NSBitmapImageRep {
        let size = view.bounds.size
        let scale = 3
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
        let target = expected.usingColorSpace(.sRGB)!
        return pixels(of: view, region: region, minimumAlpha: minimumAlpha).contains { pixel in
            abs(pixel.redComponent - target.redComponent) < 0.025
                && abs(pixel.greenComponent - target.greenComponent) < 0.025
                && abs(pixel.blueComponent - target.blueComponent) < 0.025
        }
    }
}

private final class StatsTextCheckView: NSView {
    var text = ""
    var line = NSRect.zero
    var font = NSFont.systemFont(ofSize: 10)
    var color = NSColor.black
    var alignment = NSTextAlignment.left

    override func draw(_ dirtyRect: NSRect) {
        drawText(text, in: line, font: font, color: color, alignment: alignment)
    }
}

private final class HeroTextCheckView: NSView {
    let font = fittedMeterFont("100%", width: 38, size: 14, weight: .bold)

    override func draw(_ dirtyRect: NSRect) {
        drawText("100%", in: NSRect(x: 0, y: 25, width: 48, height: 17), font: font,
                 color: DocksidePalette(dark: true).fiveHour(.claude), alignment: .center)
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
        */BubblePanel.swift|*/main.swift) continue ;;
    esac
    source_files+=("$source")
done

swiftc -module-cache-path "$temp_dir/modules" -parse-as-library "$temp_dir/BubblePanelCheck.swift" "${source_files[@]}" -o "$temp_dir/check"
"$temp_dir/check"
