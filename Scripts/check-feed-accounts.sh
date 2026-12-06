#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT

cat "$repo_root/Sources/Dockside/Usage.swift" > "$temp_dir/FeedAccountsCheck.swift"
cat >> "$temp_dir/FeedAccountsCheck.swift" <<'SWIFT'
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let selectedTheme: DocksideTheme = .material
    let selectedTemperatureUnit: TemperatureUnit = .system

    @objc func toggleOpenAtLogin(_ sender: NSMenuItem) {}
    @objc func selectTheme(_ sender: NSMenuItem) {}
    @objc func selectTemperatureUnit(_ sender: NSMenuItem) {}
}

private let sample = """
{"accounts":[
 {"maker":"Anthropic","name":"Claude","state":"ok","at":"2026-11-17T01:01:21Z","windows":[
   {"label":"5 hours","used":100,"resetsAt":"2099-11-17T03:20:00Z"},
   {"label":"week","used":52,"resetsAt":"2099-11-20T11:00:00Z"}]},
 {"maker":"OpenAI","name":"Codex","state":"ok","at":"2026-11-17T01:01:21Z","windows":[
   {"label":"week","used":61,"resetsAt":"2099-11-22T01:42:45Z"}]},
 {"maker":"Anthropic","name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","color":"#D9923F","windows":[
   {"label":"5 hours","used":7,"resetsAt":"2099-11-17T02:30:00Z"},
   {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"}]}]}
"""

private let antigravitySample = """
{
  "status": "SUCCESS",
  "command": {
    "name": "usage",
    "data": {
      "groups": [
        {
          "name": "Gemini Models",
          "buckets": [
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.286947, "reset_time": "2026-12-08T07:21:12Z"},
            {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.662023, "reset_time": "2026-12-04T18:48:27Z"}
          ]
        }
      ]
    }
  }
}
"""

private func accounts(_ json: String) -> [FeedAccount] {
    (try! JSONDecoder().decode(UsageFeed.self, from: Data(json.utf8)).accounts) ?? []
}

private func describe(_ readings: [UsageReading]) -> String {
    readings.map { reading in
        let used = reading.used.map { String(format: "%.0f", $0) } ?? "--"
        return "\(reading.label)=\(used)"
    }.joined(separator: " ")
}

private func hex(_ reading: UsageReading, dark: Bool = true) -> String {
    let color = DocksidePalette(dark: dark).provider(reading.provider).usingColorSpace(.sRGB) ?? .black
    return String(format: "#%02X%02X%02X",
                  Int((color.redComponent * 255).rounded()),
                  Int((color.greenComponent * 255).rounded()),
                  Int((color.blueComponent * 255).rounded()))
}

private func hexOf(_ color: NSColor) -> String {
    let color = color.usingColorSpace(.sRGB) ?? .black
    return String(format: "#%02X%02X%02X",
                  Int((color.redComponent * 255).rounded()),
                  Int((color.greenComponent * 255).rounded()),
                  Int((color.blueComponent * 255).rounded()))
}

@main
struct FeedAccountsCheck {
    @MainActor
    static func main() async {
        // A hang regression fails fast instead of stalling the script.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            fputs("TIMEOUT: check-feed-accounts hung\n", stderr)
            _exit(124)
        }
        let all = accounts(sample)
        let unique = UsageClient.accountNames(from: " Work, codex, WORK, CoDeX, work ")
        assert(unique == ["Work", "codex"], "Expected one configured account per case-insensitive name")
        let uniqueReadings = UsageClient.feedReadings(from: all, names: unique)
        assert(Set(uniqueReadings.compactMap(\.account)) == ["feed:Work", "feed:codex"])

        // a. Setting unset or empty means Codex alone, exactly as before.
        for setting in [nil, "", "  "] as [String?] {
            let readings = UsageClient.feedReadings(from: all,
                                                    names: UsageClient.accountNames(from: setting))
            assert(describe(readings) == "Codex=61", describe(readings))
            assert(hex(readings[0]) == "#38D1C2", hex(readings[0]))
        }
        print("a. unset/empty -> Codex=61 teal #38D1C2")

        // b. Two accounts in order, with the feed color and no unconfigured accounts.
        let two = UsageClient.feedReadings(from: all,
                                           names: UsageClient.accountNames(from: "Work,Codex"))
        assert(describe(two) == "Work 5h=7 Work=3 Codex=61", describe(two))
        assert(hex(two[0]) == "#D9923F" && hex(two[1]) == "#D9923F", hex(two[0]))
        assert(hex(two[2]) == "#38D1C2", hex(two[2]))
        assert(!two.contains { $0.label.hasPrefix("Claude") })
        print("b. Work,Codex -> \(describe(two)); colors \(hex(two[0])) \(hex(two[1])) \(hex(two[2])); no Claude")

        // c. Missing account, missing color, bad color.
        let codexOnly = accounts(
            "{\"accounts\":[{\"name\":\"Codex\",\"state\":\"ok\",\"at\":\"2026-11-17T01:01:21Z\",\"windows\":[{\"label\":\"week\",\"used\":61,\"resetsAt\":\"2099-11-22T01:42:45Z\"}]}]}")
        let missing = UsageClient.feedReadings(from: codexOnly,
                                               names: UsageClient.accountNames(from: "Work,Codex"))
        assert(describe(missing) == "Work=-- Codex=61", describe(missing))
        let neutral = DocksidePalette(dark: true).provider(.feed(colorHex: nil))
        for json in [
            "{\"accounts\":[{\"name\":\"Work\",\"state\":\"ok\",\"at\":\"2026-11-17T00:24:17Z\",\"windows\":[{\"label\":\"week\",\"used\":3,\"resetsAt\":\"2099-11-20T20:00:00Z\"}]}]}",
            "{\"accounts\":[{\"name\":\"Work\",\"state\":\"ok\",\"at\":\"2026-11-17T00:24:17Z\",\"color\":\"banana\",\"windows\":[{\"label\":\"week\",\"used\":3,\"resetsAt\":\"2099-11-20T20:00:00Z\"}]}]}"
        ] {
            let readings = UsageClient.feedReadings(from: accounts(json),
                                                    names: UsageClient.accountNames(from: "Work"))
            assert(describe(readings) == "Work=3", describe(readings))
            assert(DocksidePalette(dark: true).provider(readings[0].provider) == neutral)
        }
        assert(DocksidePalette(dark: true).provider(.feed(colorHex: nil)) == neutral)
        print("c. missing account -> \(describe(missing)); absent and invalid color -> labelColor neutral")

        // d. Spaces and empty entries are trimmed and skipped.
        let messy = UsageClient.feedReadings(from: all,
                                             names: UsageClient.accountNames(from: " Work , ,Codex "))
        assert(describe(messy) == describe(two), describe(messy))
        print("d. \" Work , ,Codex \" -> \(describe(messy))")

        // e. A color that is not a string decodes as absent and spoils nothing else.
        let oddOnUnconfigured = """
        {"accounts":[
         {"name":"Spare","state":"ok","at":"2026-11-17T01:01:21Z","color":42,"windows":[
           {"label":"week","used":9,"resetsAt":"2099-11-22T01:42:45Z"}]},
         {"name":"Codex","state":"ok","at":"2026-11-17T01:01:21Z","windows":[
           {"label":"week","used":61,"resetsAt":"2099-11-22T01:42:45Z"}]}]}
        """
        let oddCodex = UsageClient.feedReadings(from: accounts(oddOnUnconfigured),
                                                names: UsageClient.accountNames(from: nil))
        assert(describe(oddCodex) == "Codex=61", describe(oddCodex))
        assert(hex(oddCodex[0]) == "#38D1C2", hex(oddCodex[0]))

        let oddOnConfigured = """
        {"accounts":[
         {"name":"Work","state":"ok","at":"2026-11-17T00:24:17Z","color":42,"windows":[
           {"label":"week","used":3,"resetsAt":"2099-11-20T20:00:00Z"}]},
         {"name":"Codex","state":"ok","at":"2026-11-17T01:01:21Z","windows":[
           {"label":"week","used":61,"resetsAt":"2099-11-22T01:42:45Z"}]}]}
        """
        let oddWork = UsageClient.feedReadings(from: accounts(oddOnConfigured),
                                               names: UsageClient.accountNames(from: "Work,Codex"))
        assert(describe(oddWork) == "Work=3 Codex=61", describe(oddWork))
        assert(DocksidePalette(dark: true).provider(oddWork[0].provider) == neutral)
        assert(describe([oddWork[1]]) == "Codex=61")
        for json in [
            "{\"accounts\":[{\"name\":\"Work\",\"color\":{\"hex\":\"#fff\"},\"state\":\"ok\",\"at\":\"2026-11-17T00:24:17Z\",\"windows\":[{\"label\":\"week\",\"used\":3,\"resetsAt\":\"2099-11-20T20:00:00Z\"}]}]}",
            "{\"accounts\":[{\"name\":\"Work\",\"color\":[1,2],\"state\":\"ok\",\"at\":\"2026-11-17T00:24:17Z\",\"windows\":[{\"label\":\"week\",\"used\":3,\"resetsAt\":\"2099-11-20T20:00:00Z\"}]}]}",
            "{\"accounts\":[{\"name\":\"Work\",\"color\":true,\"state\":\"ok\",\"at\":\"2026-11-17T00:24:17Z\",\"windows\":[{\"label\":\"week\",\"used\":3,\"resetsAt\":\"2099-11-20T20:00:00Z\"}]}]}"
        ] {
            let readings = UsageClient.feedReadings(from: accounts(json),
                                                    names: UsageClient.accountNames(from: "Work"))
            assert(describe(readings) == "Work=3", describe(readings))
            assert(DocksidePalette(dark: true).provider(readings[0].provider) == neutral)
        }
        print("e. non-string color -> absent; unconfigured odd account -> \(describe(oddCodex)); configured -> \(describe(oddWork)) with neutral Work")

        let malformed = accounts("""
        {"accounts":[false,{"name":"gEmInI","state":"ok","at":"2026-11-17T00:24:17.12Z",
          "color":"#FF0000","windows":[false,{"label":"5 hours","used":"bad"},
          {"label":"week","used":84.5,"resetsAt":"2099-11-20T20:00:00+00:00"}]},
          {"name":"ANTIGRAVITY","state":"ok","at":"2026-11-17T00:24:17Z",
          "windows":[{"label":"week","used":1e300,"resetsAt":"2099-11-20T20:00:00Z"}]}]}
        """)
        let neon = UsageClient.feedReadings(from: malformed, names: ["Gemini", "Antigravity"])
        assert(neon.count == 2 && neon[0].used == 84.5 && neon[1].used == nil)
        assert(neon[0].verdictLine() != nil && neon[1].verdictLine() == nil)
        assert(neon.allSatisfy { hex($0) == "#CF52FF" && hex($0, dark: false) == "#AA1FE0" })
        assert(hex(two[2], dark: false) == "#0E766E")
        assert(UsageClient.validatedFeedURL("https://example.invalid/feed") != nil)
        assert(UsageClient.validatedFeedURL("https://account@example.invalid/feed") == nil)
        assert(UsageClient.validatedFeedURL("http://:value@example.invalid/feed") == nil)
        assert(UsageClient.validatedFeedURL("file:///tmp/feed") == nil)
        print("Gemini and Antigravity colors, isolated malformed windows, bounded percentages and URL validation passed")

        // Weekly rich color and five-hour luminous tint, dark and light.
        func tint(_ provider: UsageReading.Provider, dark: Bool) -> String {
            hexOf(DocksidePalette(dark: dark).fiveHour(provider))
        }
        func rich(_ provider: UsageReading.Provider, dark: Bool) -> String {
            hexOf(DocksidePalette(dark: dark).provider(provider))
        }
        let providers: [(String, UsageReading.Provider, [String])] = [
            ("Claude", .claude, ["#E07850", "#FFB89D", "#B04E2B", "#EA8F6E"]),
            ("Codex", .codex, ["#38D1C2", "#8FFFF4", "#0E766E", "#129E92"]),
            ("Gemini", .gemini, ["#CF52FF", "#E297FF", "#AA1FE0", "#C778EA"])
        ]
        for (name, provider, expected) in providers {
            assert(rich(provider, dark: true) == expected[0] && tint(provider, dark: true) == expected[1], name)
            assert(rich(provider, dark: false) == expected[2] && tint(provider, dark: false) == expected[3], name)
        }
        // A feed color: dark weekly is the feed's own color, the five-hour tint keeps its hue at
        // 60% saturation and full brightness; light mode steps brightness down for contrast.
        let work = UsageReading.Provider.feed(colorHex: "#CC812A")
        assert(rich(work, dark: true) == "#CC812A", rich(work, dark: true))
        let workTint = DocksidePalette(dark: true).fiveHour(work).usingColorSpace(.sRGB)!
        assert(abs(workTint.redComponent * 255 - 0xFF) < 2 && abs(workTint.greenComponent * 255 - 0xC7) < 6
               && abs(workTint.blueComponent * 255 - 0x84) < 8, tint(work, dark: true))
        let light = DocksidePalette(dark: false)
        let plate = DocksidePalette.rgb(0xF5F5F7)
        func contrast(_ color: NSColor) -> Double {
            (DocksidePalette.luminance(plate) + 0.05) / (DocksidePalette.luminance(color) + 0.05)
        }
        let lightWeekly = DocksidePalette(dark: false).provider(work)
        let lightTint = DocksidePalette(dark: false).fiveHour(work)
        assert(contrast(lightWeekly) >= 3 && contrast(lightTint) >= 2.2 && contrast(lightTint) < contrast(lightWeekly))
        let textProviders = providers.map { ($0.0, $0.1) } + [("Work", work),
            ("White feed", .feed(colorHex: "#FFFFFF")), ("Yellow feed", .feed(colorHex: "#FFFF00")),
            ("Neutral feed", .feed(colorHex: nil))]
        for (name, provider) in textProviders {
            for fiveHour in [true, false] {
                let ratio = contrast(light.usageText(provider, fiveHour: fiveHour))
                assert(ratio >= 4.5, "\(name) (5h: \(fiveHour)) text contrast is \(ratio):1")
            }
        }
        assert(hexOf(DocksidePalette(dark: true).resetText) == "#8E8E93" && hexOf(DocksidePalette(dark: false).resetText) == "#66666D")
        print("Provider weekly/5h colors: Claude, Codex, Gemini exact; Work dark \(tint(work, dark: true)), light \(hexOf(lightWeekly))/\(hexOf(lightTint))")

        // Exact tank pigments, with accessible variants for captions and pixel digits.
        let stages: [(MemoryTankStage, String, String)] = [
            (.roomy, "#34D67B", "#18874B"), (.packing, "#34D67B", "#18874B"),
            (.full, "#FFC53D", "#B07400"), (.spilling, "#FF8A1F", "#C95600"), (.flooded, "#FF453A", "#C7231A")
        ]
        for (dark, cpu, gpu) in [(true, "#2EDBD0", "#4BA3FF"), (false, "#0E8A82", "#1B6AD6")] {
            let palette = DocksidePalette(dark: dark)
            assert(hexOf(palette.cpu) == cpu && hexOf(palette.gpu) == gpu)
            assert(hexOf(palette.ramCompressed) == "#B79CFF" && hexOf(palette.parkedSwap) == "#7482C9")
            for (stage, darkHex, lightHex) in stages {
                let fill = palette.memory(stage)
                assert(hexOf(fill) == (dark ? darkHex : lightHex))
                if !dark { assert(contrast(palette.legible(fill)) >= 4.5, stage.label) }
            }
            assert(abs(palette.ghost(palette.cpu).alphaComponent - (dark ? 0.22 : 0.25)) < 0.0001)
        }
        for color in [light.primary, light.secondary, light.tertiary, light.resetText,
                      light.legible(light.parkedSwap), light.legible(light.ramCompressed)] {
            assert(contrast(color) >= 4.5)
        }
        let thermal: [(Double, String, String)] = [(35, "#3FE0C5", "#0E9C86"), (50, "#34D67B", "#169C54"),
                                                    (68, "#FFCC33", "#B77400"), (82, "#FF8A1F", "#D2600A"),
                                                    (95, "#FF453A", "#D92D20")]
        for (celsius, darkHex, lightHex) in thermal {
            assert(hexOf(DocksidePalette(dark: true).thermal(celsius)) == darkHex, "\(celsius)")
            assert(hexOf(DocksidePalette(dark: false).thermal(celsius)) == lightHex, "\(celsius)")
        }
        for celsius in stride(from: 20.0, through: 110, by: 0.5) {
            for dark in [true, false] {
                let color = DocksidePalette(dark: dark).thermal(celsius).usingColorSpace(.sRGB)!
                let neutral = abs(color.redComponent - color.greenComponent) < 0.1 && abs(color.greenComponent - color.blueComponent) < 0.1
                assert(!neutral, "thermal color at \(celsius) is neutral")
                if !dark { assert(contrast(light.legible(color)) >= 4.5, "Pixel TEMP at \(celsius)") }
            }
        }
        assert(hexOf(DocksidePalette(dark: true).thermal(52)) != "#F5F5F7")
        print("Cockpit colors exact in both appearances, ghost alpha 22%/25%, thermal stops and ramp never neutral")

        let now = UsageDate.parse("2026-12-04T17:00:00Z")!
        func localReadings(_ json: String) -> [UsageReading] {
            switch UsageClient.parseAntigravity(Data(json.utf8), now: now) {
            case .readings(let readings): return readings
            case .unavailable: return []
            }
        }
        let gemini = localReadings(antigravitySample)
        assert(gemini.map(\.label) == ["Gemini 5h", "Gemini"])
        assert(gemini.map { $0.percentageText(at: now) } == ["34%", "71%"])
        assert(abs(gemini[0].used! - 33.7977) < 0.00001 && abs(gemini[1].used! - 71.3053) < 0.00001)
        assert(gemini.map(\.isWeekly) == [false, true])
        assert(gemini.map(\.duration) == [5 * 3600, 7 * 86400])
        assert(gemini.map(\.resetsAt) == [UsageDate.parse("2026-12-04T18:48:27Z"), UsageDate.parse("2026-12-08T07:21:12Z")])
        assert(gemini.allSatisfy { $0.observedAt == now && $0.stateIsOK && $0.account == "gemini" })
        assert(gemini.allSatisfy { $0.provider == .gemini && hex($0) == "#CF52FF" && hex($0, dark: false) == "#AA1FE0" })
        print("agy usage -> Gemini 5h=34% Gemini=71%; neon purple #CF52FF (dark) #AA1FE0 (light)")

        assert(localReadings(antigravitySample.replacingOccurrences(of: "Gemini Models", with: "Other Models")) == gemini)
        assert(localReadings(antigravitySample.replacingOccurrences(of: "gemini-", with: "model-")) == gemini)
        assert(localReadings(antigravitySample.replacingOccurrences(of: "0.286947", with: "1.01")) == [gemini[0]])
        assert(localReadings(antigravitySample.replacingOccurrences(of: "0.662023", with: "-0.01")) == [gemini[1]])
        assert(localReadings(antigravitySample.replacingOccurrences(of: "0.286947", with: "true")) == [gemini[0]])
        assert(localReadings(antigravitySample.replacingOccurrences(of: "2026-12-08T07:21:12Z", with: "invalid")) == [gemini[0]])
        let noValidBuckets = antigravitySample.replacingOccurrences(of: "0.286947", with: "1.01")
            .replacingOccurrences(of: "0.662023", with: "-0.01")
        for rejected in [noValidBuckets, antigravitySample.replacingOccurrences(of: "SUCCESS", with: "ERROR")] {
            guard case .unavailable = UsageClient.parseAntigravity(Data(rejected.utf8), now: now) else {
                fatalError("Invalid agy JSON should be unavailable")
            }
        }
        print("agy usage -> Gemini bucket IDs and group names matched; malformed buckets, out-of-range fractions and non-SUCCESS rejected")

        // Epoch-0 reset_time marks an unstarted window; it is omitted, not shown as "--".
        let unstarted = antigravitySample.replacingOccurrences(of: "2026-12-04T18:48:27Z", with: "1970-01-01T00:00:00Z")
            .replacingOccurrences(of: "0.662023", with: "1")
        assert(localReadings(unstarted) == [gemini[1]], describe(localReadings(unstarted)))
        print("agy usage -> unstarted epoch-0 5h bucket omitted; weekly kept")

        // A fresh reset (every Gemini window unstarted) clears a stale reading; failures keep it.
        func isUnavailable(_ result: UsageClient.ReadResult) -> Bool {
            if case .unavailable = result { return true }
            return false
        }
        let stale = [UsageReading(label: "Gemini", provider: .gemini, duration: 7 * 86400, used: 100,
                                  resetsAt: UsageDate.parse("2026-12-05T07:21:12Z"), observedAt: now,
                                  stateIsOK: true, account: "gemini", isWeekly: true)]
        let reset = antigravitySample.replacingOccurrences(of: "2026-12-04T18:48:27Z", with: "1970-01-01T00:00:00Z")
            .replacingOccurrences(of: "2026-12-08T07:21:12Z", with: "1970-01-01T00:00:00Z")
            .replacingOccurrences(of: "0.662023", with: "1").replacingOccurrences(of: "0.286947", with: "1")
        let resetResult = UsageClient.parseAntigravity(Data(reset.utf8), now: now)
        guard case .readings(let resetReadings) = resetResult, resetReadings.isEmpty else {
            fatalError("A full reset should parse to empty readings")
        }
        assert(UsageClient.antigravityReadings(after: resetResult, previous: stale) == [])
        let epochNotFull = reset.replacingOccurrences(of: "\"remaining_fraction\": 1,", with: "\"remaining_fraction\": 0.5,")
        let failures = [noValidBuckets, reset.replacingOccurrences(of: "SUCCESS", with: "ERROR"), epochNotFull,
                        reset.replacingOccurrences(of: "1970-01-01T00:00:00Z", with: "invalid"), "{\"status\":"]
        for failure in failures {
            let result = UsageClient.parseAntigravity(Data(failure.utf8), now: now)
            assert(isUnavailable(result), failure)
            assert(UsageClient.antigravityReadings(after: result, previous: stale) == stale)
        }
        print("agy usage -> full reset clears a stale 100% reading; ERROR, malformed, epoch-not-full and bad JSON keep it")

        // A full weekly dated before the epoch is malformed, not unstarted: it keeps the stale reading.
        let preEpoch = antigravitySample.replacingOccurrences(of: "2026-12-04T18:48:27Z", with: "1970-01-01T00:00:00Z")
            .replacingOccurrences(of: "2026-12-08T07:21:12Z", with: "1969-12-31T23:59:59Z")
            .replacingOccurrences(of: "0.662023", with: "1").replacingOccurrences(of: "0.286947", with: "1")
        let preEpochResult = UsageClient.parseAntigravity(Data(preEpoch.utf8), now: now)
        assert(isUnavailable(preEpochResult), preEpoch)
        assert(UsageClient.antigravityReadings(after: preEpochResult, previous: stale) == stale)
        print("agy usage -> pre-epoch full weekly is malformed and keeps the stale 100% reading")

        // An unstarted 5h window alone never proves the weekly window reset: stale weekly usage stays.
        let fiveHourUnstarted = antigravitySample.replacingOccurrences(of: "2026-12-04T18:48:27Z", with: "1970-01-01T00:00:00Z")
            .replacingOccurrences(of: "0.662023", with: "1")
        let bothEpoch = fiveHourUnstarted.replacingOccurrences(of: "2026-12-08T07:21:12Z", with: "1970-01-01T00:00:00Z")
        let unstartedFiveHourOnly = [
            bothEpoch.replacingOccurrences(of: "0.286947", with: "0.5"),
            bothEpoch.replacingOccurrences(of: "0.286947", with: "true"),
            bothEpoch.replacingOccurrences(of: "\"window\": \"weekly\"", with: "\"window\": \"monthly\""),
            fiveHourUnstarted.replacingOccurrences(of: "2026-12-08T07:21:12Z", with: "invalid"),
            fiveHourUnstarted.replacingOccurrences(of: "0.286947", with: "1.01")
        ]
        for failure in unstartedFiveHourOnly {
            let result = UsageClient.parseAntigravity(Data(failure.utf8), now: now)
            assert(isUnavailable(result), failure)
            assert(UsageClient.antigravityReadings(after: result, previous: stale) == stale)
        }
        let bothUnstarted = UsageClient.parseAntigravity(Data(reset.utf8), now: now)
        guard case .readings(let bothUnstartedReadings) = bothUnstarted, bothUnstartedReadings.isEmpty else {
            fatalError("Both windows unstarted should parse to empty readings")
        }
        assert(UsageClient.antigravityReadings(after: bothUnstarted, previous: stale) == [])
        print("agy usage -> unstarted 5h with a started, malformed or missing weekly keeps a stale reading; both unstarted clears it")

        // antigravityOutput against real child scripts: never blocks, always kills and reaps.
        let scripts = FileManager.default.temporaryDirectory.appendingPathComponent("agy-check-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scripts) }
        func script(_ name: String, _ body: String) -> String {
            let url = scripts.appendingPathComponent(name)
            try! "#!/bin/bash\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }
        func output(_ path: String, timeout: Duration = .seconds(10)) async -> Data? {
            await UsageClient.antigravityOutput(at: path, run: OSAllocatedUnfairLock(initialState: UsageClient.AntigravityRun()),
                                                timeout: timeout)
        }
        func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
        // The child must already be reaped when the call returns, so no polling.
        func childGone(_ pidFile: String) -> Bool {
            let pid = Int32(((try? String(contentsOfFile: pidFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))!
            return kill(pid, 0) == -1 && errno == ESRCH
        }
        func waitForFile(_ path: String) async {
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: path) { try? await Task.sleep(for: .milliseconds(50)) }
            assert(FileManager.default.fileExists(atPath: path), "child never started")
        }
        let clock = ContinuousClock()

        // a. Normal exit with valid JSON.
        let jsonFile = scripts.appendingPathComponent("usage.json")
        try! antigravitySample.write(to: jsonFile, atomically: true, encoding: .utf8)
        let normal = await output(script("normal.sh", "cat '\(jsonFile.path)'"))
        assert(normal != nil && localReadings(String(decoding: normal!, as: UTF8.self)) == gemini)
        print("agy child -> normal exit parsed to Gemini 5h=34% Gemini=71%")

        // b. A child that outlives the timeout is killed and the call returns promptly.
        let slowPID = scripts.appendingPathComponent("slow.pid").path
        var slow: Data?
        let slowTime = await clock.measure { slow = await output(script("slow.sh", "echo $$ > '\(slowPID)'\nexec sleep 60"), timeout: .seconds(1)) }
        assert(slow == nil && seconds(slowTime) < 4, "timeout took \(slowTime)")
        assert(childGone(slowPID), "timed-out child still alive")
        print("agy child -> timeout returns nil in \(String(format: "%.1f", seconds(slowTime)))s and the child is gone")

        // c. Cancelling the production entry point mid-run kills the child and returns promptly.
        let cancelPID = scripts.appendingPathComponent("cancel.pid").path
        let cancelPath = script("cancel.sh", "echo $$ > '\(cancelPID)'\nexec sleep 60")
        let worker = Task.detached { await UsageClient.fetchAntigravity(at: cancelPath, timeout: .seconds(10)) }
        await waitForFile(cancelPID)
        var cancelled = false
        let cancelTime = await clock.measure {
            worker.cancel()
            cancelled = isUnavailable(await worker.value)
        }
        assert(cancelled && seconds(cancelTime) < 3, "cancel took \(cancelTime)")
        assert(childGone(cancelPID), "cancelled child still alive")
        print("agy child -> fetchAntigravity cancel returns unavailable in \(String(format: "%.2f", seconds(cancelTime)))s and the child is gone")

        // d. A helper still writing after the wrapper exits is read to EOF, not truncated.
        let delayedPath = script("delayed.sh", "( sleep 0.25; cat '\(jsonFile.path)' ) &\nexit 0")
        let delayed = await output(delayedPath)
        assert(delayed.map { String(decoding: $0, as: UTF8.self) } == antigravitySample, "delayed output truncated")
        print("agy child -> late helper output after wrapper exit read in full (\(delayed!.count) bytes)")

        // e0. Parent stdout closed (launchd GUI app): pipe() hands out fd 1, yet the child still gets its stdout.
        let closedStdoutPath = script("closed-stdout.sh", "cat '\(jsonFile.path)'")
        let savedStdout = dup(STDOUT_FILENO)
        assert(savedStdout > STDERR_FILENO)
        var closedStdout: Data?
        do {
            defer {
                dup2(savedStdout, STDOUT_FILENO)
                close(savedStdout)
            }
            close(STDOUT_FILENO)
            closedStdout = await output(closedStdoutPath)
        }
        assert(closedStdout.map { String(decoding: $0, as: UTF8.self) } == antigravitySample, "closed stdout lost child output")
        assert(localReadings(String(decoding: closedStdout!, as: UTF8.self)) == gemini)
        print("agy child -> output read in full with the parent's stdout closed")

        // e. Rapid repeats of instant exits, self-killed children and output never hang or leave a child.
        let burstPID = scripts.appendingPathComponent("burst.pid").path
        let instant = script("instant.sh", "echo $$ > '\(burstPID)'\nexit 0")
        let failing = script("failing.sh", "echo $$ > '\(burstPID)'\nexit 3")
        let selfKill = script("selfkill.sh", "echo $$ > '\(burstPID)'\nkill -9 $$")
        let chatty = script("chatty.sh", "echo $$ > '\(burstPID)'\nprintf '{\"ok\":1}'")
        let burst = await clock.measure {
            for round in 0..<40 {
                let kinds: [(String, Data?)] = [(instant, Data()), (failing, nil), (selfKill, nil),
                                                (chatty, Data("{\"ok\":1}".utf8))]
                let (path, expected) = kinds[round % 4]
                let result = await output(path, timeout: .seconds(5))
                assert(result == expected, "round \(round): \(String(describing: result))")
                assert(childGone(burstPID), "round \(round): child not reaped")
            }
        }
        assert(seconds(burst) < 20, "burst took \(burst)")
        print("agy child -> 40 rapid instant/failing/self-killed/output runs reaped and finished in \(String(format: "%.1f", seconds(burst)))s")

        let feedURL = UsageClient.validatedFeedURL("https://example.invalid/feed")!
        for setting in ["Codex, Gemini", " aNtIgRaViTy "] {
            let names = UsageClient.accountNames(from: setting)
            assert(UsageClient.feedCoversAntigravity(url: feedURL, names: names))
            assert(!UsageClient.feedCoversAntigravity(url: nil, names: names))
        }
        assert(!UsageClient.feedCoversAntigravity(url: feedURL, names: ["Codex", "Gemini Work"]))
        print("agy usage -> skipped when the configured feed covers Gemini or Antigravity")

        let codexWindows = """
        {"name":"Codex","state":"ok","at":"2026-12-04T16:00:00Z","windows":[
          {"label":"5 hours","used":42,"resetsAt":"2026-12-04T21:00:00Z"},
          {"label":"week","used":61,"resetsAt":"2026-12-08T20:00:00Z"}]
        """
        func codexReadings(resetField: String) -> [UsageReading] {
            UsageClient.feedReadings(from: accounts("{\"accounts\":[\(codexWindows)\(resetField)}]}"), names: ["Codex"])
        }
        let withoutResets = codexReadings(resetField: "")
        assert(describe(withoutResets) == "Codex 5h=42 Codex=61")
        assert(withoutResets.allSatisfy { $0.bankedResets == nil && $0.availableResets(at: now).isEmpty })
        assert(codexReadings(resetField: ",\"resets\":true") == withoutResets)
        let emptyResets = codexReadings(resetField: ",\"resets\":[]")
        assert(emptyResets.allSatisfy { $0.bankedResets == [] && $0.availableResets(at: now).isEmpty })

        let withResets = codexReadings(resetField: """
        ,"resets":[
          {"kind":"full","title":"Full reset","expiresAt":"2026-12-01T20:00:00Z"},
          false,
          {"kind":"full","title":"Full reset","expiresAt":"2026-12-12T20:00:00Z"},
          {"kind":"full","title":"Full reset","expiresAt":"invalid"},
          {"kind":"full","title":"Full reset","expiresAt":"2026-12-25T20:00:00.000Z"}]
        """)
        let expiries = [UsageDate.parse("2026-12-12T20:00:00Z")!, UsageDate.parse("2026-12-25T20:00:00Z")!]
        assert(describe(withResets) == describe(withoutResets))
        for reading in withResets {
            assert(reading.bankedResets?.count == 3)
            let available = reading.availableResets(at: now)
            assert(available.map(\.expiresAt) == expiries)
            assert(available.map(\.kind) == ["full", "full"] && available.map(\.title) == ["Full reset", "Full reset"])
            assert(reading.availableResets(at: expiries[0]).map(\.expiresAt) == [expiries[1]])
            assert(reading.availableResets(at: expiries[1]).isEmpty)
        }
        print("Banked resets -> 2 available (Dec 12 and Dec 25); malformed, absent and empty values preserve windows")
        print("Feed account checks passed")
    }
}
SWIFT

source_files=()
for source in "$repo_root"/Sources/Dockside/*.swift; do
    case "$source" in
        */Usage.swift|*/main.swift) continue ;;
    esac
    source_files+=("$source")
done

swiftc -module-cache-path "$temp_dir/modules" -parse-as-library "$temp_dir/FeedAccountsCheck.swift" "${source_files[@]}" -o "$temp_dir/check"
"$temp_dir/check"
