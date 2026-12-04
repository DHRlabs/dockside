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
        let readings = [
            UsageReading.empty("Claude 5h", provider: .claude),
            UsageReading.empty("Claude", provider: .claude),
            UsageReading.empty("Work 5h", provider: .feed(colorHex: nil)),
            UsageReading.empty("A very long Work account label", provider: .feed(colorHex: nil)),
            UsageReading.empty("Codex", provider: .codex),
            UsageReading.empty("Gemini", provider: .gemini)
        ]
        let height: CGFloat = 58
        let widths = BubblePanel.meterWidths(height: height, readings: readings)
        let normal = BubblePanel.normalMinimum(height: height, count: 6, meterWidth: widths.readableMinimum)
        let fit = BubblePanel.meterLayout(height: height, available: normal, count: 6,
                                        naturalMeterWidth: widths.natural, minimumMeterWidth: widths.readableMinimum)!
        let fonts = BubblePanel.fittedMeterFonts(height: height, readings: readings, meterWidth: fit.meterWidth)
        let longest = readings.map { ceil(textSize($0.label, font: fonts.name).width) }.max()!
        assert(longest + ceil(textSize("100%", font: fonts.percent).width) + fonts.gap <= fit.meterWidth + 0.001)
        assert(fit.width <= normal)

        let compact = BubblePanel.compactMeterLayout(available: 250, count: 6)!
        assert(compact.meterWidth == 34 && compact.gap == 6 && compact.width == 250)
        assert(BubblePanel.compactMeterLayout(available: 249, count: 6) == nil)
        for (count, cap) in [(1, 216), (2, 216), (3, 216), (4, 216), (5, 268), (6, 320), (7, 372)] {
            let layout = BubblePanel.compactMeterLayout(available: 1000, count: count)!
            assert(layout.width == CGFloat(cap))
            if count >= 4 { assert(layout.meterWidth == 44) }
        }

        func left(_ width: CGFloat, _ previous: DockStage? = nil) -> DockStage {
            BubblePanel.stage(available: width, previous: previous, height: height, readings: readings)
        }
        let leftStages: [(CGFloat, DockStage, DockStage)] = [
            (normal, .normal, .compact), (250, .compact, .pinchedPlus), (118, .pinchedPlus, .pinched),
            (48, .pinched, .micro), (28, .micro, .hidden)
        ]
        for (minimum, wider, narrower) in leftStages {
            assert(left(minimum) == wider)
            assert(left(minimum - 0.01, wider) == narrower)
            assert(left(minimum + 5.99, narrower) == narrower)
            assert(left(minimum + 6, narrower) == wider)
        }

        let desktop = DockButton(provider: "com.example", providerSession: UUID().uuidString,
                                 buttonID: "com.example.desktop", presentation: .desktopStrip,
                                 label: "Show Desktop", tooltip: "", enabled: true, toggled: false,
                                 symbol: nil, registrationOrder: 0)
        _ = NSApplication.shared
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
        print("Dock ladders with and without desktop, six readable meters, hysteresis, backing pixels, hover clamping, glass corners, RAM colors and captions, retained stats and text alignment passed")
    }

    @MainActor private static func containsColor(_ expected: NSColor, in view: NSView) -> Bool {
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
        let target = expected.usingColorSpace(.sRGB)!
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      pixel.alphaComponent > 0.9 else { continue }
                if abs(pixel.redComponent - target.redComponent) < 0.025
                    && abs(pixel.greenComponent - target.greenComponent) < 0.025
                    && abs(pixel.blueComponent - target.blueComponent) < 0.025 { return true }
            }
        }
        return false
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
