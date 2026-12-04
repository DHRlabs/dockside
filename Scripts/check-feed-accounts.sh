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

@main
struct FeedAccountsCheck {
    @MainActor
    static func main() {
        let all = accounts(sample)

        // a. Setting unset or empty means Codex alone, exactly as before.
        for setting in [nil, "", "  "] as [String?] {
            let readings = UsageClient.feedReadings(from: all,
                                                    names: UsageClient.accountNames(from: setting))
            assert(describe(readings) == "Codex=61", describe(readings))
            assert(hex(readings[0]) == "#3FBFB2", hex(readings[0]))
        }
        print("a. unset/empty -> Codex=61 teal #3FBFB2")

        // b. Two accounts in order, with the feed color and no unconfigured accounts.
        let two = UsageClient.feedReadings(from: all,
                                           names: UsageClient.accountNames(from: "Work,Codex"))
        assert(describe(two) == "Work 5h=7 Work=3 Codex=61", describe(two))
        assert(hex(two[0]) == "#D9923F" && hex(two[1]) == "#D9923F", hex(two[0]))
        assert(hex(two[2]) == "#3FBFB2", hex(two[2]))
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
        assert(hex(oddCodex[0]) == "#3FBFB2", hex(oddCodex[0]))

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

        let feedURL = UsageClient.validatedFeedURL("https://example.invalid/feed")!
        for setting in ["Codex, Gemini", " aNtIgRaViTy "] {
            let names = UsageClient.accountNames(from: setting)
            assert(UsageClient.feedCoversAntigravity(url: feedURL, names: names))
            assert(!UsageClient.feedCoversAntigravity(url: nil, names: names))
        }
        assert(!UsageClient.feedCoversAntigravity(url: feedURL, names: ["Codex", "Gemini Work"]))
        print("agy usage -> skipped when the configured feed covers Gemini or Antigravity")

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
