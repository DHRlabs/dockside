#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT

# Usage.swift and BubblePanel.swift join the check in one file so its fileprivate
# readings and compact layout are both in reach.
cat "$repo_root/Sources/Dockside/Usage.swift" \
    "$repo_root/Sources/Dockside/BubblePanel.swift" > "$temp_dir/FableHoverCheck.swift"
cat >> "$temp_dir/FableHoverCheck.swift" <<'SWIFT'
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let selectedTheme: DocksideTheme = .material
    let selectedTemperatureUnit: TemperatureUnit = .system

    @objc func toggleOpenAtLogin(_ sender: NSMenuItem) {}
    @objc func selectTheme(_ sender: NSMenuItem) {}
    @objc func selectTemperatureUnit(_ sender: NSMenuItem) {}
}

/// The main Claude account payload, with the weekly limit scoped to Fable.
private let withFable = """
{"five_hour":{"utilization":18,"resets_at":"2099-11-17T03:20:00+00:00"},
 "seven_day":{"utilization":41,"resets_at":"2099-11-22T00:00:00+00:00"},
 "limits":[{"kind":"weekly_all","group":"weekly","percent":2,"severity":"normal","resets_at":"2099-11-22T00:00:00.285359+00:00","scope":null,"is_active":true},{"kind":"weekly_scoped","group":"weekly","percent":0,"severity":"normal","resets_at":"2099-11-22T00:00:00.285524+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"is_active":false}]}
"""

/// The same payload with no Fable entry at all.
private let withoutFable = """
{"five_hour":{"utilization":18,"resets_at":"2099-11-17T03:20:00+00:00"},
 "seven_day":{"utilization":41,"resets_at":"2099-11-22T00:00:00+00:00"},
 "limits":[{"kind":"weekly_all","group":"weekly","percent":2,"resets_at":"2099-11-22T00:00:00.285359+00:00","scope":null}]}
"""

private let feedWithFable = """
{"accounts":[{"name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","color":"#D9923F","windows":[
   {"label":"5 hours","used":7,"resetsAt":"2099-11-17T02:30:00Z"},
   {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"},
   {"label":"Fable","used":46,"resetsAt":"2099-11-20T20:00:00Z"}]}]}
"""

private let feedWithoutFable = """
{"accounts":[{"name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","color":"#D9923F","windows":[
   {"label":"5 hours","used":7,"resetsAt":"2099-11-17T02:30:00Z"},
   {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"}]}]}
"""

private struct CheckFeed: Decodable { let accounts: [FeedAccount]? }

private func accounts(_ json: String) -> [FeedAccount] {
    (try! JSONDecoder().decode(CheckFeed.self, from: Data(json.utf8)).accounts) ?? []
}

private func response(_ json: String) -> ClaudeResponse {
    try! JSONDecoder().decode(ClaudeResponse.self, from: Data(json.utf8))
}

private func describe(_ readings: [UsageReading]) -> String {
    readings.map { reading in
        let used = reading.used.map { String(format: "%.0f", $0) } ?? "--"
        return "\(reading.label)=\(used)"
    }.joined(separator: " ")
}

private func hover(_ readings: [UsageReading]) -> [UsageReading] { readings }
private func bubble(_ readings: [UsageReading]) -> [UsageReading] { readings.filter { !$0.hoverOnly } }

private func hex(_ reading: UsageReading) -> String {
    hex(meterFillColor(for: reading, palette: DocksidePalette(dark: true)))
}

private func hex(_ color: NSColor) -> String {
    let color = color.usingColorSpace(.sRGB) ?? .black
    return String(format: "#%02X%02X%02X",
                  Int((color.redComponent * 255).rounded()),
                  Int((color.greenComponent * 255).rounded()),
                  Int((color.blueComponent * 255).rounded()))
}

private let violet = "#7F74F2"
private let workTint = hex(DocksidePalette(dark: true).fiveHour(.feed(colorHex: "#D9923F")))
private let canvas = NSColor(srgbRed: 15 / 255.0, green: 19 / 255.0, blue: 26 / 255.0, alpha: 1)
private let scale = 4
private let dockHeight: CGFloat = 50

/// The bubble meters drawn the way the app draws them, on a plate, at 4x.
@MainActor
private func renderBubble(_ bubble: [UsageReading], fable: [UsageReading], now: Date, height: CGFloat = dockHeight,
                          theme: DocksideTheme = .material, dark: Bool = true)
    -> (rep: NSBitmapImageRep, layout: (inset: CGFloat, gap: CGFloat, columnWidth: CGFloat, width: CGFloat)) {
    _ = NSApplication.shared
    let layout = BubblePanel.normalLayout(height: height, count: BubblePanel.groups(bubble).count)
    let view = UsageMetersView(frame: NSRect(x: 0, y: 0, width: layout.width, height: height))
    view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    view.readings = bubble
    view.fableReadings = fable
    view.theme = theme
    view.now = now
    return (draw(view, plate: dark ? canvas : DocksidePalette(dark: false).plate), layout)
}

@MainActor
private func draw(_ view: NSView, plate: NSColor = canvas) -> NSBitmapImageRep {
    let size = view.bounds.size
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width.rounded(.up)) * scale,
                               pixelsHigh: Int(size.height.rounded(.up)) * scale, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)))
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    plate.setFill()
    NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 15, yRadius: 15).fill()
    view.displayIgnoringOpacity(view.bounds, in: context)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

private func pixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> String {
    hex(rep.colorAt(x: x, y: y) ?? .black)
}

private func near(_ a: String, _ b: String) -> Bool {
    func parts(_ s: String) -> [Int] { (0..<3).map { Int(s.dropFirst(1 + $0 * 2).prefix(2), radix: 16)! } }
    return zip(parts(a), parts(b)).allSatisfy { abs($0 - $1) <= 3 }
}

/// How far between `from` and `to` a pixel sits, read off the red channel (colors are sRGB hex strings).
private func fraction(_ pixel: String, from: String, to: String) -> Double {
    func red(_ s: String) -> Double { Double(Int(s.dropFirst(1).prefix(2), radix: 16)!) }
    return (red(pixel) - red(from)) / (red(to) - red(from))
}

/// Bounding box (in pixels) of every pixel that differs between two renders, or nil.
private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, rows: ClosedRange<Int>? = nil)
    -> (x: ClosedRange<Int>, y: ClosedRange<Int>)? {
    assert(a.pixelsWide == b.pixelsWide && a.pixelsHigh == b.pixelsHigh)
    var xs: [Int] = [], ys: [Int] = []
    precondition(a.samplesPerPixel == 4 && b.samplesPerPixel == 4)
    let left = a.bitmapData!
    let right = b.bitmapData!
    for y in rows ?? (0...(a.pixelsHigh - 1)) {
        for x in 0..<a.pixelsWide {
            let l = y * a.bytesPerRow + x * 4
            let r = y * b.bytesPerRow + x * 4
            if left[l] != right[r] || left[l + 1] != right[r + 1]
                || left[l + 2] != right[r + 2] || left[l + 3] != right[r + 3] {
                xs.append(x)
                ys.append(y)
            }
        }
    }
    guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return nil }
    return (x0...x1, y0...y1)
}

/// Pixel rows (4x, y down) of a span given in points from the bottom of a bubble `height` tall.
private func rows(_ low: CGFloat, _ high: CGFloat, height: CGFloat) -> ClosedRange<Int> {
    Int(((height - high) * CGFloat(scale)).rounded())...Int(((height - low) * CGFloat(scale)).rounded())
}

/// Counts pixels near `color` within points x0...x1 across the points y0...y1 of a render.
private func count(_ rep: NSBitmapImageRep, _ color: String, x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>,
                   height: CGFloat) -> Int {
    let target = DocksidePalette.rgb(UInt32(color.dropFirst(), radix: 16)!).usingColorSpace(rep.colorSpace)!
    let red = Int((target.redComponent * 255).rounded())
    let green = Int((target.greenComponent * 255).rounded())
    let blue = Int((target.blueComponent * 255).rounded())
    let bytes = rep.bitmapData!
    let columns = Int(x.lowerBound * CGFloat(scale))..<Int(x.upperBound * CGFloat(scale))
    var total = 0
    for row in rows(y.lowerBound, y.upperBound, height: height) {
        for column in columns {
            let i = row * rep.bytesPerRow + column * 4
            if bytes[i + 3] == 255, abs(Int(bytes[i]) - red) <= 3,
               abs(Int(bytes[i + 1]) - green) <= 3, abs(Int(bytes[i + 2]) - blue) <= 3 {
                total += 1
            }
        }
    }
    return total
}

/// Proves the width, position, needle clearance, and fill fraction of the Fable micro-bar.
@MainActor
private func proveSubBar(bubble: [UsageReading], fable: [UsageReading], index: Int, share: Double, now: Date,
                         height: CGFloat = dockHeight) -> String {
    let plain = renderBubble(bubble, fable: [], now: now, height: height)
    let with = renderBubble(bubble, fable: fable, now: now, height: height)
    let s = BubblePanel.scale(height)
    let diff = difference(plain.rep, with.rep)!
    let barW = 80 * s
    let meterX = Int(((plain.layout.inset + CGFloat(index) * (plain.layout.columnWidth + plain.layout.gap))
                      * CGFloat(scale)).rounded())
    let barPixels = Int((barW * CGFloat(scale)).rounded())
    // Every changed pixel sits in the sub-bar, for both single and dual windows.
    assert(abs(diff.x.lowerBound - meterX) <= 2 && abs(diff.x.upperBound + 1 - (meterX + barPixels)) <= 2,
           "\(diff.x) vs \(meterX)+\(barPixels)")
    let strip = rows(3.5 * s, 6.1 * s, height: height)
    assert(abs(diff.y.lowerBound - strip.lowerBound) <= 2 && abs(diff.y.upperBound - strip.upperBound) <= 2,
           "strip \(diff.y) vs \(strip)")
    let thickness = diff.y.upperBound - diff.y.lowerBound + 1
    assert(abs(thickness - Int(2.6 * s * CGFloat(scale))) <= 2, "Fable micro-bar spans \(thickness) pixels")
    let caretBottom = rows(8.5 * s, 8.5 * s, height: height).lowerBound
    assert(diff.y.lowerBound - caretBottom >= Int(2 * s * CGFloat(scale)), "Fable touches the caret")
    // Fill fraction and colors along the strip's middle row.
    let row = (diff.y.lowerBound + diff.y.upperBound) / 2
    let samples = (diff.x.lowerBound...diff.x.upperBound).map { pixel(with.rep, $0, row) }
    let violetCount = samples.filter { near($0, violet) }.count
    let fraction = Double(violetCount) / Double(samples.count)
    assert(abs(fraction - share) < 0.03, "fill \(fraction)")
    assert(samples.prefix(5).contains { near($0, violet) })
    assert(!samples.contains { near($0, "#E07850") || near($0, "#D9923F") })
    assert(with.rep.pixelsWide == plain.rep.pixelsWide)
    return String(format: "micro-bar x %d-%d y %d-%d, fill %.2f, color %@", diff.x.lowerBound, diff.x.upperBound,
                  diff.y.lowerBound, diff.y.upperBound, fraction, violet)
}

/// The hover card rows, dark, to read the Fable row's bar color.
@MainActor
private func hoverRowColors(_ readings: [UsageReading]) -> Set<String> {
    _ = NSApplication.shared
    let rows = HoverCardRowsView(frame: NSRect(x: 0, y: 0, width: 260, height: 24 + 48 * CGFloat(readings.count)))
    rows.appearance = NSAppearance(named: .darkAqua)
    rows.readings = readings
    let rep = draw(rows)
    return Set([violet, "#E07850", "#FFB89D", "#D9923F", workTint].filter {
        count(rep, $0, x: 0...rep.size.width, y: (1 / CGFloat(scale))...rep.size.height, height: rep.size.height) > 0
    })
}

@MainActor
private func claudeReadings(_ json: String, observedAt: Date) -> [UsageReading] {
    UsageClient.claudeReadings(from: response(json), observedAt: observedAt)
}

@main
struct FableHoverCheck {
    @MainActor
    static func main() {
        let now = Date()
        let fiveHourOnly = claudeReadings("""
        {"five_hour":{"utilization":18,"resets_at":"2099-11-17T03:20:00Z"}}
        """, observedAt: now)
        let claudeGroups = BubblePanel.groups(fiveHourOnly)
        assert(claudeGroups.map(\.name) == ["Claude"])
        assert(claudeGroups[0].fiveHour?.share(at: now) == 0.18)
        assert(claudeGroups[0].weekly?.account == UsageClient.claudeAccount && claudeGroups[0].weekly?.used == nil)

        // a. Main account: the hover card gains Claude Fable 0%, the bubble row does not.
        let main = claudeReadings(withFable, observedAt: now)
        assert(describe(hover(main)) == "Claude 5h=18 Claude=41 Claude Fable=0", describe(main))
        assert(describe(bubble(main)) == "Claude 5h=18 Claude=41", describe(bubble(main)))
        let fable = main[2]
        assert(fable.hoverOnly)
        assert(fable.percentageText(at: now) == "0%", fable.percentageText(at: now))
        assert(fable.resetLine(at: now) != nil)
        assert(hex(fable) == violet && hex(main[1]) == "#E07850" && hex(main[0]) == "#FFB89D", hex(fable))
        print("a. with Fable -> hover \(describe(hover(main))); bubble \(describe(bubble(main))); "
              + "Claude Fable \(fable.percentageText(at: now)) resets in \(fable.resetLine(at: now)!) color \(hex(fable))")

        // b. Feed account with a Fable window.
        let work = UsageClient.feedReadings(from: accounts(feedWithFable),
                                            names: UsageClient.accountNames(from: "Work"))
        assert(describe(hover(work)) == "Work 5h=7 Work=3 Work Fable=46", describe(work))
        assert(describe(bubble(work)) == "Work 5h=7 Work=3", describe(bubble(work)))
        assert(work[2].hoverOnly && !work[0].hoverOnly && !work[1].hoverOnly)
        assert(hex(work[2]) == violet && hex(work[1]) == "#D9923F", hex(work[2]))
        print("b. Work with Fable -> hover \(describe(hover(work))); bubble \(describe(bubble(work))); "
              + "Work Fable color \(hex(work[2]))")

        // c. No Fable entry and no Fable window: nothing added anywhere.
        let plain = claudeReadings(withoutFable, observedAt: now)
        assert(describe(hover(plain)) == "Claude 5h=18 Claude=41", describe(plain))
        assert(describe(hover(plain)) == describe(bubble(plain)))
        assert(!plain.contains { $0.hoverOnly })
        assert(UsageClient.fableReading(from: response(withoutFable).limits, observedAt: now) == nil)
        let plainWork = UsageClient.feedReadings(from: accounts(feedWithoutFable),
                                                 names: UsageClient.accountNames(from: "Work"))
        assert(describe(hover(plainWork)) == "Work 5h=7 Work=3", describe(plainWork))
        assert(describe(hover(plainWork)) == describe(bubble(plainWork)))
        assert(!plainWork.contains { $0.hoverOnly })
        print("c. no Fable -> \(describe(plain)) and \(describe(plainWork)), hover and bubble alike")

        // d. A malformed Fable entry is never guessed at.
        for json in [
            "{\"limits\":[{\"kind\":\"weekly_scoped\",\"scope\":{\"model\":{\"display_name\":\"Fable\"}},\"resets_at\":\"2099-11-22T00:00:00Z\"}]}",
            "{\"limits\":[{\"kind\":\"weekly_scoped\",\"percent\":5,\"scope\":{\"model\":{\"display_name\":\"Fable\"}},\"resets_at\":\"banana\"}]}",
            "{\"limits\":[{\"kind\":\"weekly_scoped\",\"percent\":\"five\",\"scope\":{\"model\":{\"display_name\":\"Fable\"}},\"resets_at\":\"2099-11-22T00:00:00Z\"}]}",
            "{\"limits\":[{\"kind\":\"weekly_all\",\"percent\":5,\"scope\":{\"model\":{\"display_name\":\"Fable\"}},\"resets_at\":\"2099-11-22T00:00:00Z\"}]}",
            "{\"limits\":[{\"kind\":\"weekly_scoped\",\"percent\":5,\"scope\":null,\"resets_at\":\"2099-11-22T00:00:00Z\"}]}",
            "{\"limits\":\"none\"}",
            "{}"
        ] {
            let decoded = response(json)
            assert(UsageClient.fableReading(from: decoded.limits, observedAt: now) == nil, json)
        }
        // The weekly and five-hour numbers still decode beside an odd limits array.
        let oddLimits = response(
            "{\"five_hour\":{\"utilization\":18,\"resets_at\":\"2099-11-17T03:20:00Z\"},\"seven_day\":{\"utilization\":41,\"resets_at\":\"2099-11-22T00:00:00Z\"},\"limits\":42}")
        assert(oddLimits.sevenDay?.utilization == 41 && oddLimits.limits == nil)
        print("d. missing percent, bad date, wrong kind, wrong scope and odd limits -> no row")

        // e. An unparseable Fable feed window gives a hover row that reads as --, never a guess,
        //    and the account still keeps the one empty meter it has without any Fable window.
        let blank = UsageClient.feedReadings(from: accounts(
            "{\"accounts\":[{\"name\":\"Work\",\"state\":\"ok\",\"at\":\"2026-11-17T00:24:17Z\",\"windows\":[{\"label\":\"Fable\",\"resetsAt\":\"2099-11-20T20:00:00Z\"}]}]}"),
                                             names: UsageClient.accountNames(from: "Work"))
        assert(describe(blank) == "Work=-- Work Fable=--", describe(blank))
        assert(describe(bubble(blank)) == "Work=--", describe(bubble(blank)))
        assert(blank[1].percentageText(at: now) == "--")
        print("e. Fable window with no used -> \(describe(blank)) in the hover card, "
              + "\(describe(bubble(blank))) in the bubble row")

        // f. The reviewer's case: five configured accounts, one with only a Fable window.
        //    The bubble readings and the compact width must be exactly main's.
        let fableOnlyFeed = """
        {"accounts":[{"name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","windows":[
           {"label":"5 hours","used":7,"resetsAt":"2099-11-17T02:30:00Z"},
           {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"}]},
          {"name":"Studio","state":"ok","at":"2026-11-17T00:24:17Z","windows":[
           {"label":"Fable","used":46,"resetsAt":"2099-11-20T20:00:00Z"}]}]}
        """
        /// The same feed with the Fable window removed, which is what main sees.
        let mainFeed = """
        {"accounts":[{"name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","windows":[
           {"label":"5 hours","used":7,"resetsAt":"2099-11-17T02:30:00Z"},
           {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"}]},
          {"name":"Studio","state":"ok","at":"2026-11-17T00:24:17Z","windows":[]}]}
        """
        let names = UsageClient.accountNames(from: "Work,Studio")
        let withRow = claudeReadings(withFable, observedAt: now)
            + UsageClient.feedReadings(from: accounts(fableOnlyFeed), names: names)
        let mainRow = claudeReadings(withoutFable, observedAt: now)
            + UsageClient.feedReadings(from: accounts(mainFeed), names: names)
        assert(describe(bubble(withRow)) == describe(bubble(mainRow)), describe(bubble(withRow)))
        assert(describe(bubble(withRow)) == "Claude 5h=18 Claude=41 Work 5h=7 Work=3 Studio=--",
               describe(bubble(withRow)))
        assert(bubble(withRow).count == 5 && mainRow.count == 5)
        let hoverExtra = hover(withRow).filter { $0.hoverOnly }.map(\.label)
        assert(hoverExtra == ["Claude Fable", "Studio Fable"], "\(hoverExtra)")
        // Five readings are three accounts: the bubble counts and sizes by account.
        let mainGroups = BubblePanel.groups(bubble(mainRow)),
            withGroups = BubblePanel.groups(bubble(withRow), fable: withRow.filter(\.hoverOnly))
        assert(mainGroups.map(\.name) == ["Claude", "Work", "Studio"] && withGroups.map(\.name) == mainGroups.map(\.name))
        let before = BubblePanel.compactMeterLayout(available: 1000, count: mainGroups.count)!
        let after = BubblePanel.compactMeterLayout(available: 1000, count: withGroups.count)!
        assert(before.width == 216 && after.width == before.width, "\(before.width) \(after.width)")
        assert(BubblePanel.normalMinimum(height: 50, count: mainGroups.count) == BubblePanel.normalMinimum(height: 50, count: withGroups.count))
        // Claude has Fable, Studio's Fable never attaches to its empty placeholder, Work has none here.
        assert(withGroups.map { $0.fable != nil } == [true, false, false], "\(withGroups.map { $0.fable != nil })")
        print("f. five readings, three accounts, one Fable-only -> bubble \(describe(bubble(withRow))); "
              + String(format: "compact %.0fpt on main and %.0fpt here; hover adds ", before.width, after.width)
              + hoverExtra.joined(separator: ", "))

        // g. Claude Fable 46 under the weekly Claude hero.
        let weeklyNow = now.addingTimeInterval(3 * 86400)
        func reading(_ label: String, _ provider: UsageReading.Provider, _ used: Double,
                     hours: Double, week: Bool = false, hoverOnly: Bool = false,
                     account: String? = nil) -> UsageReading {
            UsageReading(label: label, provider: provider, duration: week ? 7 * 86400 : 5 * 3600, used: used,
                         resetsAt: week ? weeklyNow : now.addingTimeInterval(hours * 3600),
                         observedAt: now, stateIsOK: true, hoverOnly: hoverOnly,
                         account: account, isWeekly: week && !hoverOnly)
        }
        let workColor = UsageReading.Provider.feed(colorHex: "#D9923F")
        let claudeBubble = [reading("Claude 5h", .claude, 18, hours: 3, account: "claude"), reading("Claude", .claude, 68, hours: 0, week: true, account: "claude")]
        let claudeFable = reading("Claude Fable", .claude, 46, hours: 0, week: true, hoverOnly: true, account: "claude")
        let claudeGroup = BubblePanel.groups(claudeBubble, fable: [claudeFable])
        assert(claudeGroup.count == 1 && claudeGroup[0].fable != nil && claudeGroup[0].fiveHour?.label == "Claude 5h"
               && claudeGroup[0].weekly?.label == "Claude")
        let claudeProof = proveSubBar(bubble: claudeBubble, fable: [claudeFable], index: 0, share: 0.46, now: now)
        assert(BubblePanel.normalMinimum(height: dockHeight, count: BubblePanel.groups(claudeBubble).count)
               == BubblePanel.normalMinimum(height: dockHeight, count: BubblePanel.groups(bubble(claudeBubble + [claudeFable])).count))
        assert(describe(bubble(claudeBubble + [claudeFable])) == "Claude 5h=18 Claude=68")
        let hoverClaude = hoverRowColors(claudeBubble + [claudeFable])
        assert(hoverClaude == [violet, "#E07850", "#FFB89D"], "\(hoverClaude)")
        print("g. Claude Fable 46 -> one Claude account (5h over weekly, widths unchanged); \(claudeProof); "
              + "hover Fable row \(hex(claudeFable))")

        // h. The same for the feed account Work.
        let workBubble = [reading("Work 5h", workColor, 7, hours: 2, account: "feed:Work"), reading("Work", workColor, 3, hours: 0, week: true, account: "feed:Work")]
        let workFable = reading("Work Fable", workColor, 46, hours: 0, week: true, hoverOnly: true, account: "feed:Work")
        let workProof = proveSubBar(bubble: workBubble, fable: [workFable], index: 0, share: 0.46, now: now)
        let hoverWork = hoverRowColors(workBubble + [workFable])
        assert(hoverWork == [violet, "#D9923F", workTint], "\(hoverWork)")
        print("h. Work Fable 46 -> bubble meters Work 5h, Work; \(workProof); hover Fable row \(hex(workFable))")

        // i. No Fable reading for the account: the drawing is untouched, pixel for pixel.
        let stranger = reading("Other Fable", .claude, 30, hours: 0, week: true, hoverOnly: true, account: "other")
        let none = renderBubble(claudeBubble, fable: [], now: now)
        let unrelated = renderBubble(claudeBubble, fable: [stranger], now: now)
        assert(difference(none.rep, unrelated.rep) == nil)
        assert(difference(none.rep, renderBubble(workBubble, fable: [], now: now).rep) != nil)
        print("i. no matching Fable reading -> bubble pixels identical to the no-Fable drawing")

        // k. The reviewer's case: "Work" (five-hour only) beside "Work 5h" (week and Fable), built
        //    through the feed. Only the Work 5h account's weekly meter gets the sub-bar.
        let twin = UsageClient.feedReadings(from: accounts("""
        {"accounts":[{"name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","windows":[
           {"label":"5 hours","used":7,"resetsAt":"2099-11-17T02:30:00Z"}]},
          {"name":"Work 5h","state":"ok","at":"2026-11-17T00:24:17Z","windows":[
           {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"},
           {"label":"Fable","used":46,"resetsAt":"2099-11-20T20:00:00Z"}]}]}
        """), names: ["Work", "Work 5h"])
        assert(describe(bubble(twin)) == "Work 5h=7 Work 5h=3", describe(bubble(twin)))
        let twinBubble = bubble(twin), twinFable = twin.filter { $0.hoverOnly }
        assert(twinFable.count == 1)
        let twinGroups = BubblePanel.groups(twinBubble, fable: twinFable)
        assert(twinGroups.count == 2 && twinGroups[0].fable == nil && twinGroups[1].fable != nil)
        assert(twinGroups.map(\.name) == ["Work", "Work 5h"])
        assert(twinGroups[0].fiveHour != nil && twinGroups[0].weekly == nil)
        assert(twinGroups[1].weekly != nil && twinGroups[1].fiveHour == nil)
        let twinProof = proveSubBar(bubble: twinBubble, fable: twinFable, index: 1, share: 0.46, now: now)
        print("k. Work + Work 5h -> five-hour-only Work gets none; Work 5h weekly account only; \(twinProof)")

        // l. A Fable-only account: its empty placeholder draws no sub-bar, the hover row stays.
        let only = UsageClient.feedReadings(from: accounts(fableOnlyFeed), names: ["Studio"])
        assert(describe(bubble(only)) == "Studio=--" && hover(only).filter { $0.hoverOnly }.count == 1)
        assert(BubblePanel.groups(bubble(only), fable: only.filter { $0.hoverOnly })[0].fable == nil)
        let onlyPlain = renderBubble(bubble(only), fable: [], now: now)
        assert(difference(onlyPlain.rep, renderBubble(bubble(only), fable: only.filter { $0.hoverOnly }, now: now).rep) == nil)
        // The same name with no weekly window, as a five-hour account, never gets one either.
        let fiveOnly = UsageClient.feedReadings(from: accounts(feedWithFable), names: ["Work"])
        assert(BubblePanel.groups([fiveOnly[0]], fable: fiveOnly.filter { $0.hoverOnly })[0].fable == nil)
        print("l. Fable-only Studio -> bubble Studio=--, no sub-bar (pixels identical), hover row Studio Fable kept")

        // m. Compare single and dual windows, with identical hero and header lanes.
        let codex = reading("Codex", .codex, 100, hours: 0, week: true, account: "feed:Codex")
        let gemini = reading("Gemini 5h", .gemini, 66, hours: 2, account: "feed:Gemini")
        let stackedBubble = claudeBubble + [codex, gemini]
        let singleClaude = [claudeBubble[1], codex, gemini]
        for height in [CGFloat(48), 50, 58] {
            for theme in DocksideTheme.allCases {
                let s = BubblePanel.scale(height)
                let stacked = renderBubble(stackedBubble, fable: [claudeFable], now: now, height: height, theme: theme)
                let single = renderBubble(singleClaude, fable: [claudeFable], now: now, height: height, theme: theme)
                let layout = stacked.layout
                let barW = 80 * s
                func bar(_ index: Int) -> ClosedRange<CGFloat> {
                    let x = layout.inset + CGFloat(index) * (layout.columnWidth + layout.gap)
                    return x...(x + barW)
                }
                func ink(_ rep: NSBitmapImageRep, _ color: String, _ x: ClosedRange<CGFloat>,
                         _ y0: CGFloat, _ y1: CGFloat) -> Int {
                    count(rep, color, x: x, y: (y0 * s)...(y1 * s), height: height)
                }
                let context = "\(height)pt \(theme)"
                let primary = "#F5F5F7"
                let claude = bar(0)
                let pct = (claude.upperBound + 4 * s)...(claude.lowerBound + layout.columnWidth)
                assert(ink(stacked.rep, "#FFB89D", claude, 28.5, 33.1) > 20, "5h rider: \(context)")
                assert(ink(single.rep, "#FFB89D", claude, 28.5, 33.1) == 0, "Single window drew a rider")
                assert(ink(stacked.rep, "#FFB89D", (claude.lowerBound + 55 * s)...(claude.lowerBound + layout.columnWidth), 27.5, 35.5) > 20,
                       "Missing 5h percentage: \(context)")
                assert(ink(stacked.rep, primary, pct, 11.5, 25.5) > 20, "Missing weekly percentage: \(context)")
                assert(difference(stacked.rep, single.rep, rows: rows(0.5, 26 * s, height: height)) == nil,
                       "Single window moved the hero lane: \(context)")

                for (rep, x, header, tint, pace) in [
                    (stacked.rep, bar(0), "Claude", "#E07850", stackedBubble[1].pace(at: now)!),
                    (single.rep, bar(0), "Claude", "#E07850", singleClaude[0].pace(at: now)!),
                    (stacked.rep, bar(1), "Codex", "#38D1C2", codex.pace(at: now)!),
                    (stacked.rep, bar(2), "Gemini", "#E297FF", gemini.pace(at: now)!)
                ] {
                    let paceX = x.lowerBound + barW * CGFloat(pace)
                    let caretX = (paceX - 3 * s)...(paceX + 3 * s)
                    assert(ink(rep, tint, x, 14.75, 23.75) > 20, "Missing hero fill for \(header): \(context)")
                    assert(ink(rep, primary, caretX, 8.5, 11.75) > 15, "Missing caret for \(header): \(context)")
                    assert(ink(rep, primary, caretX, 24.75, 25.75) > 0, "Missing needle overhang: \(context)")
                    let headerX = x.lowerBound...(x.lowerBound + 18 * s)
                    let columns = Int(headerX.upperBound * CGFloat(scale)) - Int(headerX.lowerBound * CGFloat(scale))
                    let headerPixels = columns * rows(36 * s, 47.75 * s, height: height).count
                    assert(headerPixels - ink(rep, hex(canvas), headerX, 36, 47.75) > 20,
                           "Missing account mark for \(header): \(context)")
                    assert(ink(rep, violet, x, 6.75, 13.5) == 0, "Fable entered the needle gutter: \(context)")
                    // Style A: the pace needle's cleared gutter leaves 1pt of backdrop on each side.
                    let clearL = (paceX - 1.75 * s)...(paceX - 1.25 * s), clearR = (paceX + 1.25 * s)...(paceX + 1.75 * s)
                    for side in [clearL, clearR] {
                        assert(ink(rep, hex(canvas), side, 16, 22) > 0, "Pace gutter not cleared: \(header) \(context)")
                        assert(ink(rep, tint, side, 16, 22) == 0, "Fill leaked into the pace gutter: \(header) \(context)")
                    }
                    // Ten chunky blocks: the farthest block gap from the needle shows the backdrop.
                    let blockW = (barW - 1.4 * s * 9) / 10
                    let gaps = (0..<9).map { x.lowerBound + CGFloat($0 + 1) * (blockW + 1.4 * s) - 0.7 * s }
                    let gapX = gaps.max { abs($0 - paceX) < abs($1 - paceX) }!
                    assert(ink(rep, hex(canvas), (gapX - 0.25 * s)...(gapX + 0.25 * s), 16, 22) > 0,
                           "Weekly blocks have no gap: \(header) \(context)")
                }
                // Quantized partial block: Claude 68% fills six blocks, a seventh at 0.8 alpha, then ghosts.
                do {
                    let tint = DocksidePalette.rgb(0xE07850)
                    let ghost = DocksidePalette.mix(canvas, tint, 0.22)
                    let partial = hex(DocksidePalette.mix(ghost, tint, 0.8))
                    let blockW = (barW - 1.4 * s * 9) / 10
                    let midY = rows(19.25 * s, 19.25 * s, height: height).lowerBound
                    func block(_ i: Int) -> String {
                        pixel(stacked.rep, Int(((claude.lowerBound + CGFloat(i) * (blockW + 1.4 * s) + blockW / 2)
                                                * CGFloat(scale)).rounded()), midY)
                    }
                    assert(near(block(0), "#E07850") && near(block(3), "#E07850"), "Full blocks \(block(0)) \(block(3)): \(context)")
                    let blockAlpha = fraction(block(6), from: block(9), to: "#E07850")
                    assert(abs(blockAlpha - 0.8) < 0.1, "Partial block alpha \(blockAlpha) (\(block(6)) vs \(partial)): \(context)")
                    let ghostMix = fraction(block(9), from: hex(canvas), to: "#E07850")
                    assert(ghostMix > 0.15 && ghostMix < 0.35, "Ghost block \(block(9)) mix \(ghostMix): \(context)")
                }
                // Ten slanted 5h ticks on the Claude rider (18% -> one full, one 0.8 partial, rest ghost).
                do {
                    let tint = DocksidePalette.rgb(0xFFB89D)
                    let ghost = DocksidePalette.mix(canvas, tint, 0.22)
                    let partial = hex(DocksidePalette.mix(ghost, tint, 0.8))
                    let pitch = 5 * s, tickW = max(1.2 * s, pitch - 2 * s)
                    let paceX = claude.lowerBound + 50 * s * CGFloat(stackedBubble[0].pace(at: now)!)
                    let row = rows(30.8 * s, 30.8 * s, height: height).lowerBound
                    func tick(_ i: Int) -> String {
                        pixel(stacked.rep, Int(((claude.lowerBound + CGFloat(i) * pitch + 0.5 * s + tickW / 2)
                                                * CGFloat(scale)).rounded()), row)
                    }
                    assert(near(tick(0), "#FFB89D"), "Rider tick 0 \(tick(0)): \(context)")
                    let tickAlpha = fraction(tick(1), from: tick(9), to: "#FFB89D")
                    assert(abs(tickAlpha - 0.8) < 0.1, "Rider partial tick alpha \(tickAlpha) (\(tick(1)) vs \(partial)): \(context)")
                    let tickGhost = fraction(tick(9), from: hex(canvas), to: "#FFB89D")
                    assert(tickGhost > 0.15 && tickGhost < 0.35 && near(tick(5), tick(9)), "Rider ghost ticks \(tickGhost): \(context)")
                    for i in 1..<10 {
                        let gapX = claude.lowerBound + CGFloat(i) * pitch - 0.5 * s
                        guard abs(gapX - paceX) > 2 * s else { continue }
                        assert(near(pixel(stacked.rep, Int((gapX * CGFloat(scale)).rounded()), row), hex(canvas)),
                               "Rider tick \(i) has no gap: \(context)")
                    }
                    // The 5h percentage sits left-aligned 6pt past the 50pt rider.
                    let first = (claude.lowerBound + 50 * s + 5.5 * s)...(claude.lowerBound + 50 * s + 11 * s)
                    assert(ink(stacked.rep, "#FFB89D", first, 27.5, 35.5) > 0, "5h percent not left-aligned: \(context)")
                    assert(ink(stacked.rep, "#FFB89D", (claude.lowerBound + 50 * s + 0.75 * s)...(claude.lowerBound + 50 * s + 5 * s),
                               27.5, 35.5) == 0, "5h percent crowds the rider: \(context)")
                }
                assert(ink(stacked.rep, violet, pct, 0.25, 49.75) == 0, "Fable entered the percent column: \(context)")
            }
            _ = proveSubBar(bubble: stackedBubble, fable: [claudeFable], index: 0, share: 0.46, now: now, height: height)
            _ = proveSubBar(bubble: singleClaude, fable: [claudeFable], index: 0, share: 0.46, now: now, height: height)
        }
        let light = DocksidePalette(dark: false)
        let nearLimit = light.usageText(.codex, fiveHour: false)
        for color in [light.primary, light.resetText, light.secondary, nearLimit, light.usageText(.claude, fiveHour: true)] {
            let contrast = (DocksidePalette.luminance(light.plate) + 0.05) / (DocksidePalette.luminance(color) + 0.05)
            assert(contrast >= 4.5, "Light bubble text contrast: \(contrast)")
        }
        let lightBubble = renderBubble([codex], fable: [], now: now, theme: .ticks, dark: false)
        let x = lightBubble.layout.inset
        assert(count(lightBubble.rep, hex(nearLimit), x: (x + 84)...(x + 122), y: 11.5...27.5, height: 50) > 20,
               "Hero percentage must use the accessible text tint")
        print("m. Uniform headers and Style A heroes (10 chunky blocks, partial alpha, cleared pace gutter) and 10 slanted 5h ticks at 48/50/58pt, caret, Fable clearance, light text contrast passed")

        // j. Sample bubble for the designer, when a path is given.
        if let path = ProcessInfo.processInfo.environment["DOCKSIDE_SUBBAR_PNG"] {
            let sample = [reading("Claude 5h", .claude, 18, hours: 3, account: "claude"), reading("Claude", .claude, 41, hours: 0, week: true, account: "claude"),
                          reading("Work 5h", workColor, 7, hours: 2, account: "feed:Work"), reading("Work", workColor, 3, hours: 0, week: true, account: "feed:Work"),
                          reading("Codex", .codex, 63, hours: 0, week: true, account: "feed:Codex")]
            let fables = [reading("Claude Fable", .claude, 46, hours: 0, week: true, hoverOnly: true, account: "claude"),
                          reading("Work Fable", workColor, 12, hours: 0, week: true, hoverOnly: true, account: "feed:Work")]
            let png = renderBubble(sample, fable: fables, now: now).rep.representation(using: .png, properties: [:])!
            try! png.write(to: URL(fileURLWithPath: path))
            print("j. sample bubble written to \(path)")
        }

        // Retina previews (4x) of the ticks theme, dark and light, when a directory is given.
        if let dir = ProcessInfo.processInfo.environment["DOCKSIDE_RENDER_DIR"] {
            let sample = [reading("Claude 5h", .claude, 18, hours: 3, account: "claude"), reading("Claude", .claude, 41, hours: 0, week: true, account: "claude"),
                          reading("Work 5h", workColor, 7, hours: 2, account: "feed:Work"), reading("Work", workColor, 3, hours: 0, week: true, account: "feed:Work"),
                          reading("Codex", .codex, 63, hours: 0, week: true, account: "feed:Codex"),
                          reading("Gemini 5h", .gemini, 66, hours: 2, account: "feed:Gemini")]
            let fables = [reading("Claude Fable", .claude, 46, hours: 0, week: true, hoverOnly: true, account: "claude")]
            for (tag, dark) in [("d", true), ("l", false)] {
                let rep = renderBubble(sample, fable: fables, now: now, theme: .ticks, dark: dark).rep
                let url = URL(fileURLWithPath: dir).appendingPathComponent("left-\(tag)-ticks-50-normal.png")
                try! rep.representation(using: .png, properties: [:])!.write(to: url)
                print("render \(url.path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
            }
        }

        assert(hex(DocksidePalette(dark: false).fable) == "#5B4FD6")
        assert(hex(DocksidePalette(dark: false).provider(.claude)) == "#B04E2B")
        assert(hex(DocksidePalette(dark: true).provider(.gemini)) == "#CF52FF")
        print("Fable hover checks passed")
    }
}
SWIFT

source_files=()
for source in "$repo_root"/Sources/Dockside/*.swift; do
    case "$source" in
        */Usage.swift|*/BubblePanel.swift|*/main.swift) continue ;;
    esac
    source_files+=("$source")
done

swiftc -module-cache-path "$temp_dir/modules" -parse-as-library "$temp_dir/FableHoverCheck.swift" "${source_files[@]}" -o "$temp_dir/check"
cp -R "$repo_root/Sources/Dockside/AccountIcons" "$temp_dir/"
"$temp_dir/check"
