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
@MainActor
private func draw(_ view: NSView) -> Data {
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep.tiffRepresentation!
}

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
            withGroups = BubblePanel.groups(withRow)
        assert(mainGroups.map(\.name) == ["Claude", "Work", "Studio"] && withGroups.map(\.name) == mainGroups.map(\.name))
        let before = BubblePanel.compactMeterLayout(available: 1000, count: mainGroups.count)!
        let after = BubblePanel.compactMeterLayout(available: 1000, count: withGroups.count)!
        assert(before.width == 216 && after.width == before.width, "\(before.width) \(after.width)")
        assert(BubblePanel.normalMinimum(height: 50, count: mainGroups.count) == BubblePanel.normalMinimum(height: 50, count: withGroups.count))
        assert(withGroups.map { $0.fable != nil } == [true, false, true])
        let overlay = UsageOverlayView(frame: .zero)
        overlay.now = now
        let meters = UsageMetersView(frame: .zero)
        meters.now = now
        for theme in DocksideTheme.allCases {
            meters.theme = theme
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                meters.appearance = NSAppearance(named: appearance)
                overlay.appearance = meters.appearance
                for stage in [DockStage.normal, .compact, .pinchedPlus, .pinched, .micro] {
                    let width = stage == .normal ? BubblePanel.normalMinimum(height: 50, count: mainGroups.count)
                        : stage == .compact ? 216 : stage == .pinchedPlus ? 91 : stage == .pinched ? 48 : 24
                    meters.frame = NSRect(x: 0, y: 0, width: width, height: 50)
                    meters.stage = stage
                    meters.readings = mainRow
                    let baseline = draw(meters)
                    meters.readings = withRow
                    assert(draw(meters) == baseline, "Fable painted in the \(stage) bubble")
                }
                overlay.update(mainRow, spark: nil, sparkSamples: [])
                overlay.frame.size = overlay.fit(maxWidth: 800)
                let baseline = draw(overlay)
                overlay.update(withRow, spark: nil, sparkSamples: [])
                overlay.frame.size = overlay.fit(maxWidth: 800)
                assert(draw(overlay) != baseline, "Fable did not change the rendered overlay")
                let spoken = overlay.accessibilityValue() as? String ?? ""
                assert(spoken.contains("Fable 0%") && spoken.contains("Fable 46%"), spoken)
            }
        }

        let direct = claudeReadings("""
        {"seven_day":{"utilization":41,"resets_at":"2099-11-22T00:00:00Z"},
         "seven_day_overage_included":{"utilization":21,"resets_at":"2099-11-22T00:00:00Z"}}
        """, observedAt: now)
        assert(describe(direct) == "Claude=41 Claude Fable=21")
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
