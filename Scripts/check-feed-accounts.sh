#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT

cat "$repo_root/Sources/Dockside/Usage.swift" > "$temp_dir/FeedAccountsCheck.swift"
cat >> "$temp_dir/FeedAccountsCheck.swift" <<'SWIFT'
import AppKit
import Network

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
    try! JSONDecoder().decode(UsageFeed.self, from: Data(json.utf8)).accounts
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

private func usageCacheEntry(key: String, used: Int, directory: URL) throws -> Data {
    let input = directory.appendingPathComponent("payload.json")
    try Data("""
    {"seven_day":{"utilization":\(used),"resets_at":"2099-11-17T01:00:00Z"}}
    """.utf8).write(to: input)
    let zstd = Process()
    let paths = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]
    guard let executable = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        fatalError("zstd is required to generate the Claude cache fixtures")
    }
    zstd.executableURL = URL(fileURLWithPath: executable)
    zstd.arguments = ["-q", "-c", input.path]
    let output = Pipe()
    zstd.standardOutput = output
    try zstd.run()
    let body = output.fileHandleForReading.readDataToEndOfFile()
    zstd.waitUntilExit()
    precondition(zstd.terminationStatus == 0 && !body.isEmpty)

    var entry = Data()
    func appendLE<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { entry.append(contentsOf: $0) }
    }
    func appendEOF(flags: UInt32, crc: UInt32) {
        appendLE(UInt64(0xf4fa_6f45_970d_41d8))
        appendLE(flags)
        appendLE(crc)
        appendLE(UInt32(0))
        appendLE(UInt32(0))
    }
    let crc = ~body.reduce(UInt32.max) { accumulator, byte in
        var value = accumulator ^ UInt32(byte)
        for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xedb8_8320) }
        return value
    }
    appendLE(UInt64(0xfcfb_6d1b_a772_5c30))
    appendLE(UInt32(5))
    appendLE(UInt32(key.utf8.count))
    appendLE(UInt64(0))
    entry.append(contentsOf: key.utf8)
    entry.append(body)
    appendEOF(flags: 1, crc: crc)
    appendEOF(flags: 0, crc: 0)
    return entry
}

private func checkClaudeUsage(in directory: URL) async throws {
    let files = FileManager.default
    let orgA = "fixture-org-a"
    let orgB = "fixture-org-b"
    func fixture(_ org: String, _ used: Int) throws -> Data {
        try usageCacheEntry(key: "1/0/https://claude.ai/api/organizations/\(org)/usage",
                            used: used, directory: directory)
    }
    func write(_ data: Data, to url: URL, at modified: Date) throws {
        try data.write(to: url, options: .atomic)
        try files.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
    func write(_ data: Data, to url: URL, at modified: timespec) throws {
        try data.write(to: url, options: .atomic)
        precondition(utimensat(AT_FDCWD, url.path, [modified, modified], 0) == 0)
        var info = stat()
        precondition(lstat(url.path, &info) == 0 && info.st_mtimespec.tv_sec == modified.tv_sec
                     && info.st_mtimespec.tv_nsec == modified.tv_nsec, "Fixture filesystem lost mtime precision")
    }
    let feedAt = "2026-11-17T01:01:21Z"
    let olderAt = UsageDate.parse(feedAt)!.addingTimeInterval(-3_600)
    let older = try fixture(orgA.uppercased(), 68)
    let other = try fixture(orgB, 98)
    try write(older, to: directory.appendingPathComponent("org-a_0"), at: olderAt)
    try write(other, to: directory.appendingPathComponent("org-b_0"), at: olderAt.addingTimeInterval(1))
    let filtered = ClaudeDesktopUsageCache(directory: directory, organizationID: orgA)
    assert(filtered.read().reading?.response.sevenDay?.utilization == 68)
    assert(ClaudeDesktopUsageCache(directory: directory).read().reading?.response.sevenDay?.utilization == 98)
    let whitespace = ClaudeDesktopUsageCache(directory: directory, organizationID: "  ")
    assert(whitespace.organizationID == nil && whitespace.read().reading?.response.sevenDay?.utilization == 98)
    let padded = ClaudeDesktopUsageCache(directory: directory, organizationID: " \(orgA)\n")
    assert(padded.read().reading?.response.sevenDay?.utilization == 68)
    guard case .readings(let olderLocal) = await UsageClient.fetchClaude(cache: filtered) else {
        fatalError("Filtered cache reading did not reach the usage client")
    }
    print("Claude cache -> case-insensitive, trimmed org finds 68%; unset and whitespace-only org find 98%")

    let crowded = directory.appendingPathComponent("crowded")
    try files.createDirectory(at: crowded, withIntermediateDirectories: false)
    let target = crowded.appendingPathComponent("org-a_0")
    try write(older, to: target, at: olderAt)
    for index in 1...450 {
        try write(other, to: crowded.appendingPathComponent("unrelated-\(index)_0"),
                  at: olderAt.addingTimeInterval(TimeInterval(index)))
    }
    let emptyCache = ClaudeDesktopUsageCache(directory: crowded, organizationID: "fixture-org-missing")
    let scanStarted = Date()
    let initialMiss = emptyCache.read(now: { scanStarted })
    let repeatMiss = emptyCache.read(now: { scanStarted.addingTimeInterval(15) })
    assert(initialMiss.filesScanned == 451 && initialMiss.reading == nil)
    assert(repeatMiss.filesScanned == 0 && repeatMiss.reading == nil)
    print("Claude cache -> org with no match scans 451 files initially and 0 on the next poll")

    let rollbackTime = scanStarted.addingTimeInterval(-60)
    let rollbackEntry = crowded.appendingPathComponent("clock-rollback_0")
    try write(fixture("fixture-org-missing", 55), to: rollbackEntry, at: rollbackTime)
    let rollback = emptyCache.read(now: { rollbackTime })
    assert(rollback.reading?.response.sevenDay?.utilization == 55 && rollback.filesScanned == 1)
    try files.removeItem(at: rollbackEntry)
    print("Claude cache -> wall-clock rollback finds a matching file outside the previous scan overlap")

    // A directory whose date has held still for a while is not re-listed on every poll, only on the
    // reconciliation interval, and any date change lists it at once.
    let settled = directory.appendingPathComponent("settled")
    try files.createDirectory(at: settled, withIntermediateDirectories: false)
    let hourAgo = Date().addingTimeInterval(-3_600)
    try write(fixture(orgA, 61), to: settled.appendingPathComponent("first_0"), at: hourAgo)
    try files.setAttributes([.modificationDate: hourAgo], ofItemAtPath: settled.path)
    let settledCache = ClaudeDesktopUsageCache(directory: settled, organizationID: orgA)
    let settledStart = Date()
    assert(settledCache.read(now: { settledStart }).reading?.response.sevenDay?.utilization == 61)
    try write(fixture(orgA, 90), to: settled.appendingPathComponent("second_0"), at: Date())
    try files.setAttributes([.modificationDate: hourAgo], ofItemAtPath: settled.path)
    let skipped = settledCache.read(now: { settledStart.addingTimeInterval(15) })
    assert(skipped.reading?.response.sevenDay?.utilization == 61, "An unchanged directory date must skip the listing")
    let reconciled = settledCache.read(now: { settledStart.addingTimeInterval(301) })
    assert(reconciled.reading?.response.sevenDay?.utilization == 90, "The reconciliation pass must find the new file")
    try write(fixture(orgA, 95), to: settled.appendingPathComponent("third_0"), at: settledStart.addingTimeInterval(310))
    let changed = settledCache.read(now: { settledStart.addingTimeInterval(316) })
    assert(changed.reading?.response.sevenDay?.utilization == 95, "A changed directory date must list at once")
    print("Claude cache -> unchanged directory date skips the listing for 5 minutes; a changed date lists at once")

    let cache = ClaudeDesktopUsageCache(directory: crowded, organizationID: orgA)
    let refreshedSecond = Int(Date().timeIntervalSince1970) - 1
    let refreshedSpec = timespec(tv_sec: refreshedSecond, tv_nsec: 500_000_000)
    let refreshedAt = Date(timeIntervalSince1970: Double(refreshedSecond) + 0.5)
    let full = cache.read(now: { refreshedAt.addingTimeInterval(-0.25) })
    assert(full.filesScanned == 451 && full.reading?.response.sevenDay?.utilization == 68)
    let updated = try fixture(orgA, 72)
    try write(updated, to: target, at: refreshedSpec)
    let incremental = cache.read(now: { refreshedAt })
    assert(incremental.filesScanned == 1 && incremental.reading?.response.sevenDay?.utilization == 72)

    let sameTimeTarget = crowded.appendingPathComponent("first-org-a_0")
    try write(fixture(orgA, 74), to: sameTimeTarget, at: refreshedSpec)
    let sameTime = cache.read(now: { refreshedAt.addingTimeInterval(0.1) })
    assert(sameTime.filesScanned == 2 && sameTime.reading?.response.sevenDay?.utilization == 74)

    let newTarget = crowded.appendingPathComponent("z-new-org-a_0")
    let newerSpec = timespec(tv_sec: refreshedSecond, tv_nsec: refreshedSpec.tv_nsec + 50)
    try write(fixture(orgA, 75), to: newTarget, at: newerSpec)
    let next = cache.read(now: { refreshedAt.addingTimeInterval(0.2) })
    assert(next.filesScanned == 3 && next.reading?.response.sevenDay?.utilization == 75)
    assert(next.reading?.savedAt == sameTime.reading?.savedAt, "Fixture must exercise Date rounding")
    guard case .readings(let newerLocal) = await UsageClient.fetchClaude(cache: cache) else {
        fatalError("Incremental cache reading did not reach the usage client")
    }
    try write(updated, to: target, at: refreshedAt.addingTimeInterval(-30))
    try write(older, to: crowded.appendingPathComponent("older-org-a_0"), at: refreshedAt.addingTimeInterval(-20))
    try files.removeItem(at: sameTimeTarget)
    try files.removeItem(at: newTarget)
    let olderResult = await UsageClient.fetchClaude(cache: cache)
    guard case .readings(let fallback) = olderResult, fallback.first?.used == 68 else {
        fatalError("Deleting the newest entry did not rediscover the best older entry")
    }
    assert(UsageClient.claudeReadings(after: olderResult, previous: newerLocal) == newerLocal)
    print("Claude cache -> rank 451 found; live update scans one file; equal and 50ns-newer mtimes both decode")
    print("Claude polling -> older cache reading cannot replace the newer 75% reading")

    let names = UsageClient.accountNames(from: "Claude,Work,Codex")
    let feedURL = UsageClient.validatedFeedURL("https://example.invalid/feed")
    let now = UsageDate.parse("2026-12-04T17:00:00Z")!
    func merge(_ local: [UsageReading], _ json: String = sample, at time: Date? = nil) -> [UsageReading] {
        UsageClient.mergedReadings(localClaude: local, feed: UsageClient.feedReadings(from: accounts(json), names: names),
                                   feedURL: feedURL, feedAccountNames: names, now: time ?? now)
    }
    let merged = merge(olderLocal)
    assert(describe(merged) == "Claude 5h=100 Claude=52 Work 5h=7 Work=3 Codex=61", describe(merged))
    let claude = merged.filter { $0.account == UsageClient.claudeAccount }
    assert(claude.count == 2 && claude.allSatisfy { $0.provider == .claude && $0.isAnthropicFeedAccount })

    // Lean providers (Grok, DeepSeek, OpenRouter) stay hidden until a current reading arrives.
    let leanNames = ["Claude", "Grok", "DeepSeek", "OpenRouter"]
    func leanMerge(_ json: String) -> [UsageReading] {
        UsageClient.mergedReadings(localClaude: [], feed: UsageClient.feedReadings(from: accounts(json), names: leanNames),
                                   feedURL: feedURL, feedAccountNames: leanNames, now: now)
    }
    let leanProviders = leanMerge(sample).map(\.provider)
    assert(!leanProviders.contains(.grok) && !leanProviders.contains(.deepseek) && !leanProviders.contains(.openrouter),
           "Dormant lean providers must stay hidden")
    let leanLive = """
        {"accounts":[
         {"maker":"xAI","name":"Grok","state":"ok","at":"2026-12-04T16:59:00Z","windows":[
           {"label":"week","used":12,"resetsAt":"2099-12-09T20:00:00Z"}]},
         {"maker":"DeepSeek","name":"deepseek","state":"ok","at":"2026-12-04T16:59:00Z","windows":[
           {"label":"week","used":30,"resetsAt":"2099-12-09T20:00:00Z"}]},
         {"maker":"OpenRouter","name":"OpenRouter","state":"ok","at":"2020-12-04T16:59:00Z","windows":[
           {"label":"week","used":5,"resetsAt":"2020-12-09T20:00:00Z"}]}]}
        """
    let leanShown = leanMerge(leanLive)
    assert(leanShown.map(\.provider).filter { $0 != .claude } == [.grok, .deepseek], describe(leanShown))
    assert(leanShown.allSatisfy { $0.barProvider == $0.provider || $0.provider == .claude })
    let seat = UsageReading(label: "Work", provider: .feed(colorHex: "#CC812A"), duration: nil, used: 3, resetsAt: nil,
                            observedAt: nil, stateIsOK: true, isAnthropicFeedAccount: true)
    assert(seat.barProvider == .claude && hexOf(DocksidePalette(dark: true).provider(seat.barProvider)) == "#E07850",
           "Every Anthropic seat's bars use Claude orange")
    assert(hexOf(DocksidePalette(dark: true).provider(seat.provider)) == "#CC812A", "The seat keeps its own color")
    let sparkPlate = DocksidePalette.rgb(0xF5F5F7)
    assert(hexOf(DocksidePalette(dark: true).spark) == "#76B900" && hexOf(DocksidePalette(dark: false).spark) == "#568A00")
    assert((DocksidePalette.luminance(sparkPlate) + 0.05) / (DocksidePalette.luminance(DocksidePalette(dark: false).spark) + 0.05) >= 3)
    for lean in [UsageReading.Provider.grok, .deepseek, .openrouter] {
        for dark in [true, false] {
            let palette = DocksidePalette(dark: dark)
            func ratio(_ color: NSColor) -> Double {
                let a = DocksidePalette.luminance(color) + 0.05, b = DocksidePalette.luminance(palette.plate) + 0.05
                return max(a, b) / min(a, b)
            }
            assert(ratio(palette.provider(lean)) >= 3 && ratio(palette.usageText(lean, fiveHour: false)) >= 4.5,
                   "\(lean) needs readable contrast, dark=\(dark)")
        }
    }
    print("Lean providers -> hidden until current; Anthropic seats' bars use Claude orange; Spark is NVIDIA green")
    assert(hex(claude[1]) == "#E07850")
    assert(hexOf(DocksidePalette(dark: true).fiveHour(claude[0].provider)) == "#FFB89D")
    print("Claude,Work,Codex -> one Claude group; newer feed wins (weekly #E07850, 5h #FFB89D)")

    let remainder = Array(merged.dropFirst(2))
    assert(merge(newerLocal) == merged, "A listed Claude must show the feed alone, never a newer local reading")
    let loggedOut = sample.replacingOccurrences(of: "\"name\":\"Claude\",\"state\":\"ok\"",
                                                 with: "\"name\":\"Claude\",\"state\":\"logged_out\"")
    assert(merge(olderLocal, loggedOut) == merge(newerLocal, loggedOut), "Local Claude leaked past a listed feed account")
    let emptyFeed = merge(olderLocal, "{\"accounts\":[]}")
    assert(emptyFeed.first?.used == nil && emptyFeed.first?.account == UsageClient.claudeAccount && !emptyFeed.contains(olderLocal[0]))
    let hoverOnly = """
    {"accounts":[{"name":"Claude","state":"ok","at":"\(feedAt)","windows":[
      {"label":"Fable","used":99,"resetsAt":"2099-11-20T11:00:00Z"}]}]}
    """
    assert(merge(olderLocal, hoverOnly).first?.used == nil && !merge(olderLocal, hoverOnly).contains(olderLocal[0]))
    let equalTime = sample.replacingOccurrences(of: feedAt, with: Date.ISO8601FormatStyle().format(olderAt))
    assert(describe(merge(olderLocal, equalTime)) == describe(merged))
    let expiredLocal = UsageDate.parse("2099-11-17T01:00:01Z")!
    assert(merge(newerLocal, at: expiredLocal) == merged)
    let otherNames = UsageClient.accountNames(from: "Work,Codex")
    let otherFeed = UsageClient.feedReadings(from: accounts(sample), names: otherNames)
    assert(UsageClient.mergedReadings(localClaude: olderLocal, feed: otherFeed, feedURL: feedURL,
                                      feedAccountNames: otherNames, now: now) == olderLocal + remainder)
    let mixedCase = UsageClient.accountNames(from: " cLaUdE , Work, Codex ")
    let mixedFeed = UsageClient.feedReadings(from: accounts(sample), names: mixedCase)
    assert(UsageClient.mergedReadings(localClaude: newerLocal, feed: mixedFeed, feedURL: feedURL,
                                      feedAccountNames: mixedCase, now: now) == merged)
    let mixedMerged = UsageClient.mergedReadings(localClaude: olderLocal, feed: mixedFeed, feedURL: feedURL,
                                                  feedAccountNames: mixedCase, now: now)
    assert(mixedMerged == merged, describe(mixedMerged))
    assert(UsageClient.feedReadings(from: accounts(hoverOnly), names: mixedCase).prefix(2).map(\.label)
        == ["Claude", "Claude Fable"])
    let workFirst = UsageClient.accountNames(from: "Work,Claude,Codex")
    let workFirstFeed = UsageClient.feedReadings(from: accounts(sample), names: workFirst)
    for feed in [workFirstFeed, mixedFeed] {
        let workFirstMerged = UsageClient.mergedReadings(localClaude: olderLocal, feed: feed, feedURL: feedURL,
                                                         feedAccountNames: workFirst, now: now)
        assert(describe(workFirstMerged) == "Work 5h=7 Work=3 Claude 5h=100 Claude=52 Codex=61", describe(workFirstMerged))
    }
    let workFirstLocal = UsageClient.mergedReadings(localClaude: newerLocal, feed: workFirstFeed, feedURL: feedURL,
                                                     feedAccountNames: workFirst, now: now)
    assert(describe(workFirstLocal) == "Work 5h=7 Work=3 Claude 5h=100 Claude=52 Codex=61", describe(workFirstLocal))
    print("Claude merge -> a listed Claude shows the feed alone; local Claude fills only when the feed omits it")
    print("Claude merge -> Work,Claude,Codex keeps Claude in the middle; mixed-case settings use canonical Claude labels")
    await checkClaudePolling(in: directory, orgA: orgA, orgB: orgB)
}

private final class FixtureDefaults: UserDefaults {
    var values: [String: String] = [:]

    override func string(forKey defaultName: String) -> String? { values[defaultName] }
}

@MainActor
private struct FeedFixture {
    let listener: NWListener
    private let requests: AsyncStream<NWConnection>
    private let queue: DispatchQueue
    private let requestCount: OSAllocatedUnfairLock<Int>

    var url: URL { URL(string: "http://\(IPv4Address.loopback):\(listener.port!.rawValue)")! }
    var count: Int { requestCount.withLock { $0 } }

    static func start() async throws -> Self {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "FeedFixture")
        let states = AsyncStream.makeStream(of: NWListener.State.self)
        let requests = AsyncStream.makeStream(of: NWConnection.self)
        let count = OSAllocatedUnfairLock(initialState: 0)
        listener.stateUpdateHandler = { states.continuation.yield($0) }
        listener.newConnectionHandler = {
            count.withLock { $0 += 1 }
            requests.continuation.yield($0)
        }
        listener.start(queue: queue)
        for await state in states.stream {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        listener.stateUpdateHandler = nil
        return Self(listener: listener, requests: requests.stream, queue: queue, requestCount: count)
    }

    func nextRequest() async -> NWConnection {
        var pending = requests.makeAsyncIterator()
        let request = await pending.next()!
        request.start(queue: queue)
        let headerEnd = Data("\r\n\r\n".utf8)
        var headers = Data()
        while headers.range(of: headerEnd) == nil {
            let chunk: Data = await withCheckedContinuation { continuation in
                request.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                    guard let data, !data.isEmpty, error == nil else {
                        preconditionFailure("Feed fixture received an incomplete HTTP request")
                    }
                    continuation.resume(returning: data)
                }
            }
            headers.append(chunk)
        }
        return request
    }

    func reply(to request: NWConnection, body: String?) {
        let status = body == nil ? "503 Service Unavailable" : "200 OK"
        let response = "HTTP/1.1 \(status)\r\nContent-Length: \(body?.utf8.count ?? 0)\r\nConnection: close\r\n\r\n\(body ?? "")"
        request.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                     completion: .contentProcessed { _ in request.cancel() })
    }

    func poll(_ poller: UsagePoller, body: String?) async {
        let task = poller.beginFeedCheck()
        reply(to: await nextRequest(), body: body)
        await task.value
    }
}

private extension UsagePoller {
    func beginClaudeCheck() -> Task<Void, Never> {
        fetchClaude()
        return claudeTask!
    }

    func finishClaudeCheck() async {
        await claudeTask?.value
    }

    func beginFeedCheck() -> Task<Void, Never> {
        fetchFeed()
        return feedTask!
    }

    func finishFeedCheck() async { await feedTask?.value }

    func publishFeedCheck() {
        synchronizeSources()
        publish()
    }

    func beginCodexCheck(at path: String) -> Task<Void, Never> {
        fetchCodex(at: path)
        return codexTask!
    }

    func checkAntigravity(at path: String) async {
        fetchAntigravity(at: path)
        await antigravityTask?.value
    }

    var localPollersAreStopped: Bool {
        claudeTask == nil && claudeTimer == nil && codexTask == nil && codexTimer == nil
            && antigravityTask == nil && antigravityTimer == nil
    }

    var localPollersAreScheduled: Bool {
        claudeTimer?.isValid == true && codexTimer?.isValid == true && antigravityTimer?.isValid == true
    }

    var feedIsStopped: Bool { feedTask == nil && feedTimer == nil }
    var nextFeedPoll: TimeInterval? { feedTimer?.fireDate.timeIntervalSinceNow }

    func fireFeedTimer() { feedTimer?.fire() }
    func fireSettingsTimer() { settingsTimer?.fire() }

    func finishLocalChecks() async {
        await claudeTask?.value
        await codexTask?.value
        await antigravityTask?.value
    }
}

@MainActor
private func checkClaudePolling(in directory: URL, orgA: String, orgB: String) async {
    let defaults = FixtureDefaults()
    defaults.values["ClaudeOrganizationID"] = orgA.uppercased()
    var published: [[UsageReading]] = []
    let poller = UsagePoller(defaults: defaults, claudeCacheDirectory: directory,
                             feedCacheURL: directory.appendingPathComponent("claude-poll-feed.json")) { published.append($0) }
    defer { poller.stop() }

    let oldOrgTask = poller.beginClaudeCheck()
    defaults.values["ClaudeOrganizationID"] = orgB
    await oldOrgTask.value
    await poller.finishClaudeCheck()
    assert(!published.joined().contains { $0.used == 68 }, "Poller published a result from the old org")
    let local = published.last ?? []
    assert(describe(local) == "Claude=98", "Poller did not immediately read the new org: \(describe(local))")
    print("Claude polling -> a pending old-org result is discarded and the new org is read immediately")

    let fixture = try! await FeedFixture.start()
    defer { fixture.listener.cancel() }
    defaults.values["UsageFeedURL"] = fixture.url.absoluteString
    defaults.values["UsageFeedAccounts"] = "Claude,Work,Codex"
    let staleFeed = UsageClient.feedReadings(from: accounts(sample), names: ["Claude", "Work", "Codex"])
    await fixture.poll(poller, body: sample)
    assert(published.last == staleFeed, "Fixture must first publish Claude from the feed")
    defaults.values["UsageFeedAccounts"] = "Work,Codex"
    poller.publishFeedCheck()
    let cleared = [UsageReading.empty("Claude", provider: .claude, duration: 7 * 86400, account: UsageClient.claudeAccount)]
    assert(published.last == cleared + Array(staleFeed.dropFirst(2)), "Removed feed Claude survived in the published rows")

    defaults.values["UsageFeedAccounts"] = "Claude,Work,Codex"
    await fixture.poll(poller, body: sample)
    assert(published.last == staleFeed)
    defaults.values.removeValue(forKey: "UsageFeedURL")
    poller.publishFeedCheck()
    assert(published.last == cleared, "Deleted feed URL left stale feed rows visible")
    print("Claude polling -> removing Claude or deleting the feed URL publishes one local Claude group")
}

@MainActor
private func checkFeedPolling(in directory: URL) async throws {
    let first = try await FeedFixture.start()
    defer { first.listener.cancel() }
    let defaults = FixtureDefaults()
    defaults.values["UsageFeedURL"] = first.url.absoluteString
    defaults.values["UsageFeedAccounts"] = "Codex,Claude"
    var published: [[UsageReading]] = []
    let poller = UsagePoller(defaults: defaults, claudeCacheDirectory: directory,
                             feedCacheURL: directory.appendingPathComponent("legacy-feed.json")) { published.append($0) }
    defer { poller.stop() }

    let claude = """
    {"name":"Claude","state":"ok","at":"2026-11-17T01:01:21Z","windows":[
      {"label":" \\tFIVE_HOUR \\n","used":18,"resetsAt":"2099-11-17T03:20:00Z"},
      {"label":"seven_day","durationMins":true,"used":41,"resetsAt":"2099-11-22T00:00:00Z"},
      {"label":" seven_day_overage_included ","used":46,"resetsAt":"2099-11-22T00:00:00Z"},
      {"label":"fable","used":98,"resetsAt":"2099-11-22T00:00:00Z"}]}
    """
    let weeklyReset = "2099-11-22T01:42:45Z"
    let older = "2026-11-17T01:01:21Z"
    let newer = "2026-11-17T02:01:21Z"
    func codex(weekly: String, fiveHour: String, used: Int, at: String) -> String {
        """
        {"name":"Codex","state":"ok","at":"\(at)","windows":[
          {"label":"five_hour","used":99,"resetsAt":"2000-11-17T03:20:00Z"},
          {"label":"\(weekly)","durationMins":10080,"used":\(used),"resetsAt":"\(weeklyReset)"},
          {"label":"\(fiveHour)","durationMins":300,"used":42,"resetsAt":"2099-11-17T03:20:00Z"},
          {"label":"week","used":98,"resetsAt":"\(weeklyReset)"}]}
        """
    }
    func feed(_ entries: String...) -> String { "{\"accounts\":[\(entries.joined(separator: ","))]}" }
    let initial = codex(weekly: " PRIMARY ", fiveHour: "secondary", used: 61, at: older)
    await first.poll(poller, body: feed(initial, claude))
    let initialRows = published.last!
    let expectedDurations: [TimeInterval?] = [18_000, 604_800, 18_000, 604_800, 604_800]
    assert(describe(initialRows) == "Codex 5h=42 Codex=61 Claude 5h=18 Claude=41 Claude Fable=46", describe(initialRows))
    assert(initialRows.map(\.duration) == expectedDurations)
    assert(initialRows.map(\.isWeekly) == [false, true, false, true, false])
    assert(initialRows.filter(\.hoverOnly).map(\.label) == ["Claude Fable"])

    let swapped = codex(weekly: "secondary", fiveHour: "primary", used: 62, at: newer)
    await first.poll(poller, body: feed(swapped, claude))
    let good = published.last!
    assert(describe(good) == "Codex 5h=42 Codex=62 Claude 5h=18 Claude=41 Claude Fable=46")

    await first.poll(poller, body: nil)
    assert(published.last == good, "HTTP failure cleared current readings")
    await first.poll(poller, body: "{")
    assert(published.last == good, "Invalid JSON cleared current readings")
    let updatedClaude = claude.replacingOccurrences(of: "\"used\":41", with: "\"used\":43")
    await first.poll(poller, body: feed(updatedClaude))
    let retained = published.last!
    assert(describe(retained) == "Codex 5h=42 Codex=62 Claude 5h=18 Claude=43 Claude Fable=46",
           "A missing account should keep its reading while the other account updates")
    for state in ["no reading", "logged out"] {
        let unavailable = swapped.replacingOccurrences(of: "\"state\":\"ok\"", with: "\"state\":\"\(state)\"")
        await first.poll(poller, body: feed(unavailable, updatedClaude))
        assert(published.last == retained, "Codex cleared on state: \(state)")
    }
    await first.poll(poller, body: feed("{\"name\":\"Codex\",\"state\":\"ok\",\"windows\":[]}", updatedClaude))
    assert(published.last == retained, "An empty window array cleared Codex")
    await first.poll(poller, body: feed(initial, updatedClaude))
    assert(published.last == retained, "An older observation replaced Codex")

    let unsupported = ["", ",\"durationMins\":12", ",\"durationMins\":true", ",\"durationMins\":\"300\"",
                       ",\"durationMins\":1e999"].map { duration in
        "{\"label\":\"primary\",\"used\":99,\"resetsAt\":\"\(weeklyReset)\"\(duration)}"
    }.joined(separator: ",")
    let unknown = "{\"name\":\"Codex\",\"state\":\"ok\",\"at\":\"\(newer)\",\"windows\":[\(unsupported)]}"
    await first.poll(poller, body: feed(unknown, updatedClaude))
    assert(published.last == retained, "Unsupported durations cleared Codex")

    let reset = UsageDate.parse(weeklyReset)!
    for response in [nil, accounts(feed(unknown))] {
        let before = UsageClient.feedReadings(after: response, previous: retained, names: ["Codex"],
                                             now: reset.addingTimeInterval(-1))
        assert(before == Array(retained.prefix(2)))
        let after = UsageClient.feedReadings(after: response, previous: retained, names: ["Codex"], now: reset)
        assert(after.count == 1 && after[0].used == nil && after[0].percentageText(at: reset) == "--",
               "Codex stayed current at its reset")
    }

    defaults.values["UsageFeedAccounts"] = "CLAUDE,CODEX"
    await first.poll(poller, body: nil)
    assert(published.last == Array(retained.dropFirst(2)) + Array(retained.prefix(2)),
           "The casing change should retain existing readings and honor the new order")
    defaults.values["UsageFeedAccounts"] = "Claude"
    await first.poll(poller, body: nil)
    assert(published.last == Array(retained.dropFirst(2)),
           "Removing a configured account kept its feed readings")
    defaults.values["UsageFeedAccounts"] = "Codex"
    await first.poll(poller, body: feed(swapped))
    assert(published.last?.last?.used == 62, "URL switch needs a retained Codex reading")

    let pendingTask = poller.beginFeedCheck()
    let pendingRequest = await first.nextRequest()
    let beforeRemoval = published.count
    defaults.values.removeValue(forKey: "UsageFeedURL")
    let lateCodex = codex(weekly: "primary", fiveHour: "secondary", used: 88, at: newer)
    first.reply(to: pendingRequest, body: feed(lateCodex))
    await pendingTask.value
    await poller.finishFeedCheck()
    assert(published.last.map(describe) == "Claude=--" && published.dropFirst(beforeRemoval).joined()
        .allSatisfy { $0.account == UsageClient.claudeAccount }, "Removing the feed URL during a poll leaked feed readings")
    defaults.values["UsageFeedURL"] = first.url.absoluteString
    await first.poll(poller, body: nil)
    assert(published.last.map(describe) == "Claude=-- Codex 5h=42 Codex=62",
           "Restoring the feed URL must restore its cached readings, never the discarded in-flight reply: \(describe(published.last!))")

    await first.poll(poller, body: feed(swapped))
    assert(published.last?.last?.used == 62, "URL switch needs a retained Codex reading")
    let second = try await FeedFixture.start()
    defer { second.listener.cancel() }
    let oldTask = poller.beginFeedCheck()
    let oldRequest = await first.nextRequest()
    defaults.values["UsageFeedURL"] = second.url.absoluteString
    defaults.values["UsageFeedAccounts"] = "Codex,Claude"
    let beforeSwitch = published.count
    first.reply(to: oldRequest, body: feed(lateCodex))
    await oldTask.value
    assert(published.last?.contains { $0.account == "feed:Codex" && $0.used != nil } == false,
           "Changing the feed URL left its previous reading visible")
    second.reply(to: await second.nextRequest(), body: feed(unknown, claude))
    await poller.finishFeedCheck()
    let replacementCodex = published.dropFirst(beforeSwitch).joined().filter { $0.account == "feed:Codex" }
    assert(replacementCodex.allSatisfy { $0.used == nil },
           "A pending response populated the replacement feed or invalid durations produced a meter")
    assert(describe(published.last!) == "Codex=-- Claude 5h=18 Claude=41 Claude Fable=46",
           "Unsupported durations affected the rest of the replacement feed")
    print("Feed polling -> trimmed labels and duration slots, isolated failures and resets, older observations, and in-flight URL changes passed")

    defaults.values["UsageFeedAccounts"] = "Claude,Work,Codex"
    await second.poll(poller, body: sample)
    assert(published.last.map(describe) == "Claude 5h=100 Claude=52 Work 5h=7 Work=3 Codex=61")
    defaults.values["UsageFeedAccounts"] = "Claude,Codex"
    poller.publishFeedCheck()
    assert(published.last.map(describe) == "Claude 5h=100 Claude=52 Codex=61", "Removing Work left its feed rows visible")
    defaults.values["UsageFeedAccounts"] = "Claude,Work,Codex"
    await second.poll(poller, body: nil)
    assert(published.last.map(describe) == "Claude 5h=100 Claude=52 Work=-- Codex=61",
           "Re-adding Work during an outage resurrected its removed readings")

    defaults.values["UsageFeedAccounts"] = "Work,Codex"
    await second.poll(poller, body: sample)
    assert(published.last.map(describe) == "Claude=-- Work 5h=7 Work=3 Codex=61")
    defaults.values["UsageFeedAccounts"] = "Codex,Work"
    poller.publishFeedCheck()
    assert(published.last.map(describe) == "Claude=-- Codex=61 Work 5h=7 Work=3", "Reordering accounts needed another feed poll")

    let feedGemini = swapped.replacingOccurrences(of: "\"Codex\"", with: "\"Gemini\"")
    defaults.values["UsageFeedAccounts"] = "Codex,Gemini"
    await second.poll(poller, body: feed(swapped, feedGemini))
    assert(published.last?.filter { $0.account == "feed:Gemini" }.count == 2)
    let agy = directory.appendingPathComponent("agy-usage-fixture")
    let localGemini = antigravitySample.replacingOccurrences(of: "2026-12-", with: "2099-12-")
    try "#!/bin/bash\ncat <<'JSON'\n\(localGemini)\nJSON\n".write(to: agy, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)

    defaults.values["UsageFeedAccounts"] = "Codex"
    await poller.checkAntigravity(at: agy.path)
    assert(published.last.map(describe) == "Claude=-- Codex 5h=42 Codex=62 Gemini 5h=34 Gemini=71"
        && published.last?.filter { $0.account == "gemini" }.count == 2,
        "An Antigravity poll kept the removed Gemini feed rows alongside its local rows")
    print("Feed accounts -> removals, reordering, and the switch to local Gemini take effect before the next feed poll")
}

@MainActor
private func checkLadderPolling(in directory: URL) async throws {
    let feed = try await FeedFixture.start()
    let separate = try await FeedFixture.start()
    defer { feed.listener.cancel(); separate.listener.cancel() }
    let defaults = FixtureDefaults()
    let endpoint = feed.url.appendingPathComponent("api/usage").absoluteString + "?fixture-private-query=1"
    let names = "cLaUdE,Studio,Extra,CoDeX,gEmInI,Grok,DeepSeek,OpenRouter"
    defaults.values["UsageFeedURL"] = endpoint
    defaults.values["UsageFeedAccounts"] = names
    let cache = directory.appendingPathComponent("ladder-cache/last-feed.json")
    let stamp = UsageDate.format(Date())
    let older = "2026-11-17T01:01:21Z"
    let reset = "2099-11-20T20:00:00Z"
    let spark = """
    {"reachable":true,"models":["fixture-model"],"tps":25.5,"tps_at":"\(older)","running":2,
     "waiting":1,"lanes_total":6,"lanes_ours":2,"checked_at":"\(stamp)"}
    """
    func window(_ used: Int, at: String = older, minutes: Int? = nil) -> String {
        let duration = minutes.map { ",\"duration_mins\":\($0)" } ?? ""
        return "{\"used\":\(used),\"measured_at\":\"\(at)\",\"resets_at\":\"\(reset)\"\(duration)}"
    }
    let ladder = """
    {"accounts":[
      {"family":"claude","key":"fixture-private-key","label":"Anthropic seat","source":"fixture",
        "five_hour":\(window(46)),"seven_day":\(window(52, at: stamp)),"fable":\(window(50))},
      {"family":"claude","key":"studio","label":"Anthropic seat","source":"fixture","seven_day":\(window(21))},
      {"family":"claude","key":"extra","label":"Anthropic seat","source":"fixture","seven_day":\(window(19))},
      {"family":"codex","key":"codex","label":"Other name","source":"fixture","primary":\(window(76, minutes: 10080)),
        "secondary":\(window(42, minutes: 300)),"five_hour":{"used":99},"seven_day":{"resets_at":"\(reset)"},
        "resets":[{"kind":"full","title":"Full reset","expiresAt":"\(reset)"}]},
      {"family":"gemini","key":"gemini","label":"Other name","source":"fixture",
        "five_hour":\(window(31)),"seven_day":\(window(63)),"fable":null},
      {"family":"grok","key":"grok","dormant":true,"source":"fixture","seven_day":\(window(88))},
      {"family":"deepseek","key":"deepseek","source":null,"seven_day":\(window(99))},
      {"family":"openrouter","key":"openrouter","dormant":true,"source":null},
      {"family":"spark","key":"spark","label":"Spark (local)"}],
     "claude_pool":[{"id":"personal","name":"Private seat","key":"fixture-private-key"},
      {"id":"studio","name":"Studio account","display_name":"Studio","color":"#764ABC","key":"studio"},
      {"id":"extra","name":"Extra","key":"extra"}],
     "spark":\(spark),"active_org":"fixture-private-org","generated_at":"\(stamp)"}
    """
    let files = FileManager.default
    let claudeDirectory = directory.appendingPathComponent("ladder-claude")
    try files.createDirectory(at: claudeDirectory, withIntermediateDirectories: false)
    let claudeEntry = try usageCacheEntry(key: "1/0/https://claude.ai/api/organizations/fixture-org/usage",
                                         used: 28, directory: claudeDirectory)
    try claudeEntry.write(to: claudeDirectory.appendingPathComponent("fixture_0"))
    let codexMarker = directory.appendingPathComponent("ladder-codex-runs")
    let geminiMarker = directory.appendingPathComponent("ladder-agy-runs")
    func cli(_ name: String, marker: URL, content: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        let script = "#!/bin/bash\nprintf 'ran\\n' >> '\(marker.path)'\n\(content)\n"
        try script.write(to: url, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }
    let codex = try cli("ladder-codex", marker: codexMarker, content: """
        [ "$1" = app-server ] || exit 2
        for n in 1 2 3; do IFS= read -r line || exit 3; done
        cat <<'JSON'
        {"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"primary":{"usedPercent":36,"windowDurationMins":10080,"resetsAt":\(Int(Date().timeIntervalSince1970) + 3600)}}}}
        JSON
        """)
    let agy = try cli("ladder-agy", marker: geminiMarker, content: """
        [ "$1" = usage ] && [ "$2" = --json ] || exit 2
        cat <<'JSON'
        \(antigravitySample.replacingOccurrences(of: "2026-12-", with: "2099-12-"))
        JSON
        """)
    var rows: [UsageReading] = []
    var status: SparkStatus?
    var sparkLog: [String?] = []
    func makePoller() -> UsagePoller {
        UsagePoller(defaults: defaults, claudeCacheDirectory: claudeDirectory, feedCacheURL: cache,
                    codexPath: codex, antigravityPath: agy,
                    onSpark: { status = $0; sparkLog.append($0?.models.first) }) { rows = $0 }
    }
    let poller = makePoller()
    poller.start()
    defer { poller.stop() }
    feed.reply(to: await feed.nextRequest(), body: ladder)
    await poller.finishFeedCheck()
    let expected = "Claude 5h=46 Claude=52 Claude Fable=50 Studio=21 Extra=19 Codex 5h=42 Codex=76 gEmInI 5h=31 gEmInI=63"
    precondition(describe(rows) == expected, describe(rows))
    precondition(rows[0].observedAt == UsageDate.parse(older) && rows[1].observedAt == UsageDate.parse(stamp))
    precondition(rows[2].hoverOnly && rows[3].isAnthropicFeedAccount && hex(rows[3]) == "#764ABC")
    precondition(rows[5].duration == 18_000 && rows[6].duration == 604_800 && rows[6].isWeekly)
    precondition(rows[6].bankedResets?.map(\.title) == ["Full reset"])
    precondition(rows[6].resetsAt == UsageDate.parse(reset) && !rows[6].isCurrent(at: rows[6].resetsAt!))
    precondition(status?.reachable == true && status?.models == ["fixture-model"] && status?.tps == 25.5
                 && status?.running == 2 && status?.waiting == 1 && status?.lanesTotal == 6 && status?.lanesOurs == 2)
    precondition((14...15.1).contains(poller.nextFeedPoll!))
    print("PASS Ladder feed renders all configured providers, seat colors, per-window dates, reset credits and Spark")

    defaults.values["SparkStatusURL"] = endpoint
    poller.fireSettingsTimer()
    poller.fireFeedTimer()
    let partial = "{\"accounts\":[],\"spark\":\(spark)}"
    feed.reply(to: await feed.nextRequest(), body: partial)
    await poller.finishFeedCheck()
    try await Task.sleep(for: .milliseconds(100))
    precondition(poller.localPollersAreStopped)
    precondition(feed.count == 2 && !files.fileExists(atPath: codexMarker.path) && !files.fileExists(atPath: geminiMarker.path))
    print("PASS Two 15-second feed polls make exactly two requests with Spark unset and equal, and launch no local pollers")

    defaults.values["SparkStatusURL"] = separate.url.absoluteString
    poller.fireSettingsTimer()
    separate.reply(to: await separate.nextRequest(), body: "{\"spark\":\(spark.replacingOccurrences(of: "fixture-model", with: "separate-model"))}")
    let deadline = ContinuousClock.now + .seconds(2)
    while status?.models != ["separate-model"] && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    precondition(status?.models == ["separate-model"] && separate.count == 1 && feed.count == 2)
    defaults.values.removeValue(forKey: "SparkStatusURL")
    let loggedBeforeRemoval = sparkLog.count
    poller.fireSettingsTimer()
    precondition(status?.models == ["fixture-model"])
    precondition(sparkLog.dropFirst(loggedBeforeRemoval) == ["fixture-model"], "Removing the Spark URL blanked the status first")
    print("PASS A distinct Spark URL polls independently and removing it returns to the shared status")

    let bytes = try Data(contentsOf: cache)
    let saved = String(decoding: bytes, as: UTF8.self)
    precondition(!saved.contains("fixture-private") && !saved.contains("Private seat"))
    poller.stop()
    let offline = makePoller()
    defer { offline.stop() }
    rows = []
    status = nil
    offline.start()
    precondition(describe(rows) == expected && status?.models == ["fixture-model"], "Cold start did not restore the cache")
    feed.reply(to: await feed.nextRequest(), body: nil)
    await offline.finishFeedCheck()
    let afterFailure = try Data(contentsOf: cache)
    precondition(describe(rows) == expected && status?.reachable == false && afterFailure == bytes)
    offline.fireFeedTimer()
    feed.reply(to: await feed.nextRequest(), body: "{")
    await offline.finishFeedCheck()
    let afterBadJSON = try Data(contentsOf: cache)
    precondition(describe(rows) == expected && afterBadJSON == bytes)
    print("PASS Disk cache restores readings and Spark on cold start and survives partial, offline and malformed replies")

    defaults.values.removeValue(forKey: "UsageFeedURL")
    offline.fireSettingsTimer()
    await offline.finishLocalChecks()
    precondition(describe(rows) == "Claude=28 Codex=36 Gemini 5h=34 Gemini=71", describe(rows))
    precondition(offline.feedIsStopped && status == nil && offline.localPollersAreScheduled)
    let codexRuns = try String(contentsOf: codexMarker, encoding: .utf8)
    let agyRuns = try String(contentsOf: geminiMarker, encoding: .utf8)
    precondition(codexRuns == "ran\n" && agyRuns == "ran\n")
    defaults.values["UsageFeedURL"] = endpoint
    offline.fireSettingsTimer()
    precondition(offline.localPollersAreStopped)
    precondition(describe(rows) == expected && status?.models == ["fixture-model"],
                 "Restoring the feed URL did not restore its cached readings: \(describe(rows))")
    feed.reply(to: await feed.nextRequest(), body: nil)
    await offline.finishFeedCheck()
    precondition(describe(rows) == expected, "Frozen local readings masked the cached feed: \(describe(rows))")
    offline.fireFeedTimer()
    feed.reply(to: await feed.nextRequest(), body: ladder)
    await offline.finishFeedCheck()
    precondition(describe(rows) == expected, "Frozen local readings masked the live feed: \(describe(rows))")
    precondition(!rows.contains { $0.label == "Codex" && $0.used == 36 } && !rows.contains { $0.used == 28 })
    print("PASS Removing the feed starts all three local pollers; restoring it cancels them, shows the cached feed offline and drops the frozen local readings")

    offline.stop()
    defaults.values["UsageFeedURL"] = separate.url.absoluteString
    let differentFeed = makePoller()
    defer { differentFeed.stop() }
    rows = []
    status = nil
    differentFeed.start()
    precondition(rows.allSatisfy { $0.used == nil } && status == nil, "Cache leaked to a different endpoint")
    separate.reply(to: await separate.nextRequest(), body: sample)
    await differentFeed.finishFeedCheck()
    precondition(rows.contains { $0.label == "Codex" && $0.used == 61 } && status == nil)
    print("PASS Cache stays scoped to the endpoint and the normal poller still accepts legacy usage JSON")

    // Agent Ladder contract edges: durationless slots, monthly slots, over-limit values, undated windows,
    // pool seats that are missing, and unpooled Claude rows that share a seat's name.
    let edge = try await FeedFixture.start()
    defer { edge.listener.cancel() }
    let edgeDefaults = FixtureDefaults()
    edgeDefaults.values["UsageFeedURL"] = edge.url.appendingPathComponent("api/usage").absoluteString
    edgeDefaults.values["UsageFeedAccounts"] = "Claude,Studio,Codex,Gemini"
    var edgeRows: [UsageReading] = []
    let edgePoller = UsagePoller(defaults: edgeDefaults, claudeCacheDirectory: claudeDirectory,
                                 feedCacheURL: directory.appendingPathComponent("edge-cache/last-feed.json")) { edgeRows = $0 }
    edgePoller.start()
    defer { edgePoller.stop() }
    func undated(_ used: Double) -> String { "{\"used\":\(used),\"resets_at\":\"\(reset)\"}" }
    let edgeBody = """
    {"accounts":[
      {"family":"claude","key":"unpooled","label":"Claude","source":"fixture","seven_day":\(window(11))},
      {"family":"claude","key":"personal-key","label":"Claude","source":"fixture",
        "five_hour":\(undated(100.1)),"seven_day":\(window(52, at: stamp))},
      {"family":"codex","key":"codex","source":"fixture","primary":\(undated(33)),"secondary":\(undated(44))},
      {"family":"gemini","key":"gemini","source":"fixture","primary":\(window(66, minutes: 43200)),
        "secondary":\(window(77, minutes: 43200))}],
     "claude_pool":[{"id":"personal","name":"Private seat","key":"personal-key"},
      {"id":"studio","name":"Studio account","display_name":"Studio","color":"#764ABC","key":"studio-key"}],
     "generated_at":"\(stamp)"}
    """
    edge.reply(to: await edge.nextRequest(), body: edgeBody)
    await edgePoller.finishFeedCheck()
    precondition(describe(edgeRows) == "Claude 5h=100 Claude=52 Studio=-- Codex 5h=33 Codex=44 Gemini=--", describe(edgeRows))
    precondition(edgeRows[0].used == 100 && edgeRows[0].observedAt == UsageDate.parse(stamp),
                 "An over-limit or undated window was dropped, or not clamped and dated by generated_at")
    precondition(edgeRows[3].duration == 18_000 && edgeRows[4].duration == 604_800 && edgeRows[4].isWeekly,
                 "Durationless primary and secondary slots lost their default windows")
    precondition(edgeRows[2].used == nil && edgeRows[2].isAnthropicFeedAccount && hex(edgeRows[2]) == "#764ABC",
                 "An unreported pool seat lost its Claude mark or color")
    precondition(edgeRows[5].used == nil, "An explicit monthly duration became a Gemini meter")
    print("PASS Ladder contract edges: durationless slots default, monthly slots drop, 100.1 clamps, generated_at dates undated windows, pool seats lead and keep their color")

    // A reply with no accounts never wipes the cached accounts, even when none of them is current.
    let sparkOnly = try await FeedFixture.start()
    defer { sparkOnly.listener.cancel() }
    let sparkDefaults = FixtureDefaults()
    let sparkEndpoint = sparkOnly.url.appendingPathComponent("api/usage")
    sparkDefaults.values["UsageFeedURL"] = sparkEndpoint.absoluteString
    sparkDefaults.values["UsageFeedAccounts"] = "Codex"
    let sparkCache = directory.appendingPathComponent("spark-only-cache/last-feed.json")
    let sparkPoller = UsagePoller(defaults: sparkDefaults, claudeCacheDirectory: claudeDirectory, feedCacheURL: sparkCache) { _ in }
    sparkPoller.start()
    defer { sparkPoller.stop() }
    let expiredCodex = """
    {"accounts":[{"family":"codex","key":"codex","source":"fixture",
      "seven_day":{"used":50,"measured_at":"\(older)","resets_at":"2000-01-01T00:00:00Z"}}],"generated_at":"\(older)"}
    """
    sparkOnly.reply(to: await sparkOnly.nextRequest(), body: expiredCodex)
    await sparkPoller.finishFeedCheck()
    precondition(FeedCache(file: sparkCache).load(for: sparkEndpoint)?.accounts.count == 1)
    sparkPoller.fireFeedTimer()
    sparkOnly.reply(to: await sparkOnly.nextRequest(), body: "{\"accounts\":[],\"spark\":\(spark)}")
    await sparkPoller.finishFeedCheck()
    let kept = FeedCache(file: sparkCache).load(for: sparkEndpoint)
    precondition(kept?.accounts.count == 1 && kept?.spark?.models == ["fixture-model"],
                 "A Spark-only reply overwrote the cached accounts")
    print("PASS A Spark-only reply updates the cached Spark status and keeps the cached accounts")
}

@MainActor
private func checkCodexPolling(in directory: URL) async throws {
    let clock = ContinuousClock()
    let now = Int(Date().timeIntervalSince1970)
    let fiveHourReset = now + 5 * 3600
    let weeklyReset = now + 7 * 86400
    let weekly = #"{"usedPercent":67,"windowDurationMins":10080,"resetsAt":\#(weeklyReset)}"#
    let fiveHour = #"{"usedPercent":24.5,"windowDurationMins":300,"resetsAt":\#(fiveHourReset)}"#
    let credits = """
        [{"status":"available","title":"Full reset","expiresAt":\(weeklyReset)},
         {"status":"available","resetType":"codexRateLimits","title":"Rate-limit reset","expiresAt":\(fiveHourReset)},
         {"status":"used","title":"Full reset","expiresAt":\(weeklyReset)},
         {"status":"available","title":"Full reset","expiresAt":\(now - 1)},
         {"status":"available","title":"Missing kind","expiresAt":\(weeklyReset)},
         {"status":"available","title":"Full reset","expiresAt":true},
         false]
        """
    func reply(_ first: String, _ second: String, count: String = "2", creditList: String? = nil) -> String {
        """
        {"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"primary":\(first),"secondary":\(second)},"rateLimitResetCredits":{"availableCount":\(count),"credits":\(creditList ?? credits)}}}
        """.replacingOccurrences(of: "\n", with: "")
    }
    func fakeCodex(_ name: String, lines: [String] = [], then tail: String = "IFS= read -r extra", setup: String = "") throws
        -> (path: String, pidFile: URL) {
        let url = directory.appendingPathComponent("codex-\(name)")
        let pidFile = directory.appendingPathComponent("codex-\(name).pid")
        let response = lines.map { "printf '%s\\n' '\($0)'" }.joined(separator: "\n")
        try """
        #!/bin/bash
        [[ $# == 1 && $1 == app-server ]] || exit 10
        \(setup)
        IFS= read -r init && IFS= read -r initialized && IFS= read -r limits || exit 11
        [[ $init == '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"dockside","version":"0.1.0"}}}' ]] || exit 12
        [[ $initialized == '{"jsonrpc":"2.0","method":"initialized"}' ]] || exit 13
        [[ $limits == '{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}' ]] || exit 14
        printf '%s\\n' "$$" > '\(pidFile.path)'
        printf '%s\\n' '{"id":1,"result":{}}' '{"method":"configWarning","params":{"id":2}}'
        \(response)
        \(tail)
        """.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url.path, pidFile)
    }
    func requireReaped(_ pidFile: URL) throws {
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(text), pid > 0 else { fatalError("Codex fixture did not record a child PID") }
        assert(kill(pid, 0) == -1 && errno == ESRCH, "Codex fixture process \(pidFile.lastPathComponent) survived fetch")
    }
    func waitForHandshake(_ pidFile: URL) async throws {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), !text.isEmpty { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        fatalError("Codex fixture did not receive the handshake")
    }
    func read(_ result: UsageClient.ReadResult) -> [UsageReading] {
        guard case .readings(let rows) = result else { fatalError("Expected Codex readings") }
        return rows
    }
    func unavailable(_ result: UsageClient.ReadResult) -> Bool {
        if case .unavailable = result { return true }
        return false
    }
    func readFixture(_ name: String, _ response: String) async throws -> [UsageReading] {
        let fixture = try fakeCodex(name, lines: [response])
        let rows = read(await UsageClient.fetchCodex(at: fixture.path, timeout: .seconds(6)))
        try requireReaped(fixture.pidFile)
        return rows
    }

    let normalReply = reply(weekly, fiveHour)
    let replyPrefix = #"{"jsonrpc":"2.0","id":2,"#
    let normal = try fakeCodex("weekly-primary", lines: [
        #"{"jsonrpc":"2.0","id":2,"method":"server/request","params":{}}"#,
        #"{"jsonrpc":"2.0","id":2}"#,
        normalReply.replacingOccurrences(of: #""id":2"#, with: #""id":"2""#)
    ], then: """
        printf '%s' '\(replyPrefix)'
        /bin/sleep 0.05
        printf '%s\\n' '\(normalReply.dropFirst(replyPrefix.count))'
        IFS= read -r extra
        """)
    let started = clock.now
    let rows = read(await UsageClient.fetchCodex(at: normal.path, timeout: .seconds(6)))
    assert(clock.now - started < .seconds(3), "Codex fetch waited for EOF after receiving its reply")
    try requireReaped(normal.pidFile)
    assert(rows.map(\.label) == ["Codex 5h", "Codex"] && rows.map(\.used) == [24.5, 67])
    assert(rows.map(\.duration) == [5 * 3600, 7 * 86400] && rows.map(\.isWeekly) == [false, true])
    assert(rows.map { $0.resetsAt?.timeIntervalSince1970 } == [Double(fiveHourReset), Double(weeklyReset)])
    assert(rows.allSatisfy { $0.provider == .codex && $0.account == UsageClient.codexAccount && $0.isCurrent() })
    for row in rows {
        assert(row.bankedResets?.map(\.kind) == ["codexRateLimits", "full"])
        assert(row.bankedResets?.map(\.title) == ["Rate-limit reset", "Full reset"])
        assert(row.bankedResets?.map { $0.expiresAt.timeIntervalSince1970 } == [Double(fiveHourReset), Double(weeklyReset)])
    }

    let swapped = try await readFixture("five-hour-primary", reply(fiveHour, weekly))
    assert(swapped.map(\.used) == rows.map(\.used) && swapped.map(\.duration) == rows.map(\.duration))
    let expiredFiveHour = fiveHour.replacingOccurrences(of: String(fiveHourReset), with: String(now - 30))
    let expiredWeekly = weekly.replacingOccurrences(of: String(weeklyReset), with: String(now - 30))
    let duplicate = try await readFixture("duplicate-weekly", reply(expiredWeekly, weekly))
    assert(duplicate.map(\.used) == [67] && duplicate[0].isCurrent())
    let weeklyOnly = try await readFixture("expired-five-hour", reply(expiredFiveHour, weekly))
    let fiveHourOnly = try await readFixture("expired-weekly", reply(fiveHour, expiredWeekly))
    let checkedAt = Date()
    assert(weeklyOnly.map(\.used) == [67] && weeklyOnly.allSatisfy { $0.isCurrent(at: checkedAt) && $0.percentageText(at: checkedAt) != "--" },
           "An expired five-hour Codex window should leave only the current weekly meter")
    assert(fiveHourOnly.map(\.used) == [24.5] && fiveHourOnly.allSatisfy { $0.isCurrent(at: checkedAt) && $0.percentageText(at: checkedAt) != "--" },
           "An expired weekly Codex window should leave only the current five-hour meter")
    for (index, count) in ["3", "true", "2.0", #""2""#, "0"].enumerated() {
        let checked = try await readFixture("credit-count-\(index)", reply(fiveHour, weekly, count: count))
        assert(checked.map(\.used) == [24.5, 67] && checked.allSatisfy { $0.bankedResets == nil })
    }
    let noCredits = try await readFixture("no-credits", reply(weekly, "null", count: "0", creditList: "[]"))
    assert(noCredits.first?.bankedResets == [], "A valid zero-credit balance should be preserved")
    let nullErrorReply = reply(weekly, "null").replacingOccurrences(of: #""id":2"#, with: #""id":2,"error":null"#)
    let nullErrorRows = try await readFixture("null-error", nullErrorReply)
    assert(nullErrorRows.map(\.used) == [67], "A null error should allow a valid result")
    let finalLine = try fakeCodex("unterminated-reply", then: "printf '%s' '\(reply(weekly, "null"))'")
    let finalLineResult = await UsageClient.fetchCodex(at: finalLine.path)
    assert(read(finalLineResult).map(\.used) == [67], "A reply at EOF should supply usage without a final newline")
    try requireReaped(finalLine.pidFile)
    let unsupported = #"{"usedPercent":42,"windowDurationMins":1440,"resetsAt":\#(weeklyReset)}"#
    let invalid = #"{"usedPercent":true,"windowDurationMins":300,"resetsAt":\#(fiveHourReset)}"#
    let partial = try await readFixture("partial-windows", reply(invalid, weekly))
    assert(partial.map(\.used) == [67])
    for (index, response) in [
        #"{"id":2,"error":{"code":-32000,"message":"unavailable"}}"#,
        #"{"id":2,"result":{"rateLimits":[]}}"#,
        #"{"id":2,this is not json}"#,
        reply(invalid, unsupported)
    ].enumerated() {
        let fixture = try fakeCodex("rejected-\(index)", lines: [response], then: "exit 0")
        let result = await UsageClient.fetchCodex(at: fixture.path)
        try requireReaped(fixture.pidFile)
        assert(unavailable(result), "Invalid Codex reply \(index) yielded usage")
    }
    print("Codex app-server -> handshake, notifications, server requests, split and final replies, window order, and reset credits passed")

    let missing = directory.appendingPathComponent("missing-codex").path
    let missingResult = await UsageClient.fetchCodex(at: missing)
    assert(unavailable(missingResult), "Missing Codex CLI produced a reading")
    let grandchildPID = directory.appendingPathComponent("codex-grandchild.pid")
    let timed = try fakeCodex("timed-out", then: """
        /bin/sleep 30 &
        gpid=$!
        printf '%s\\n' "$gpid" > '\(grandchildPID.path)'
        wait "$gpid"
        """, setup: "trap '' TERM")
    let timeoutStart = clock.now
    let timedResult = await UsageClient.fetchCodex(at: timed.path, timeout: .seconds(1))
    let timeoutElapsed = clock.now - timeoutStart
    assert(unavailable(timedResult) && timeoutElapsed >= .seconds(1) && timeoutElapsed < .seconds(4))
    try requireReaped(timed.pidFile)
    try requireReaped(grandchildPID)
    let cancelled = try fakeCodex("cancelled", then: "exec /bin/sleep 60", setup: "trap '' TERM")
    let task = Task.detached { await UsageClient.fetchCodex(at: cancelled.path, timeout: .seconds(10)) }
    try await waitForHandshake(cancelled.pidFile)
    let cancelStart = clock.now
    task.cancel()
    let cancelledResult = await task.value
    assert(unavailable(cancelledResult) && clock.now - cancelStart < .seconds(3))
    try requireReaped(cancelled.pidFile)
    for failed in [missingResult, timedResult, cancelledResult] {
        let retained = UsageClient.codexReadings(after: failed, previous: rows)
        assert(retained == rows && retained.allSatisfy { $0.isCurrent() })
        assert(retained.allSatisfy { !$0.isCurrent(at: Date(timeIntervalSince1970: Double(weeklyReset))) })
    }

    let overCap = try fakeCodex("over-cap", then: "exec /bin/cat /dev/zero")
    let capStart = clock.now
    let cappedResult = await UsageClient.fetchCodex(at: overCap.path, timeout: .seconds(6))
    let capElapsed = clock.now - capStart
    assert(unavailable(cappedResult) && capElapsed < .seconds(3),
           "The Codex output limit should reject an unterminated stream promptly, took \(capElapsed)")
    try requireReaped(overCap.pidFile)

    let closed = try fakeCodex("closed-stdio", lines: [reply(weekly, "null")])
    let descriptors = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO]
    let saved = descriptors.map { fcntl($0, F_DUPFD_CLOEXEC, STDERR_FILENO + 1) }
    assert(saved.allSatisfy { $0 > STDERR_FILENO })
    let closedResult: UsageClient.ReadResult
    do {
        defer {
            for (descriptor, copy) in zip(descriptors, saved) {
                dup2(copy, descriptor)
                close(copy)
            }
        }
        descriptors.forEach { close($0) }
        closedResult = await UsageClient.fetchCodex(at: closed.path)
    }
    assert(read(closedResult).map(\.used) == [67])
    try requireReaped(closed.pidFile)
    print("Codex child -> timely reply, process-group timeout, cancellation, output cap, closed stdio, and reaping passed")

    let defaults = FixtureDefaults()
    defaults.values["UsageFeedAccounts"] = "Work,Codex,Claude"
    var published: [[UsageReading]] = []
    let poller = UsagePoller(defaults: defaults, claudeCacheDirectory: directory,
                             feedCacheURL: directory.appendingPathComponent("codex-poll-feed.json")) { published.append($0) }
    defer { poller.stop() }
    await poller.beginCodexCheck(at: missing).value
    assert(published.last.map(describe) == "Claude=--", "An absent Codex CLI left a standalone placeholder")
    let expired = try fakeCodex("expired", lines: [reply(expiredWeekly, "null")])
    let expiredResult = await UsageClient.fetchCodex(at: expired.path)
    assert(unavailable(expiredResult), "A reply with only expired Codex windows yielded usage")
    try requireReaped(expired.pidFile)
    await poller.beginCodexCheck(at: expired.path).value
    assert(published.last.map(describe) == "Claude=--", "An expired first reply left a standalone Codex placeholder")
    try requireReaped(expired.pidFile)

    let feed = try await FeedFixture.start()
    defer { feed.listener.cancel() }
    let weeklyFirstReset = fiveHourReset - 60
    let weeklyFirst = weekly.replacingOccurrences(of: String(weeklyReset), with: String(weeklyFirstReset))
    let weeklyFirstRows = try await readFixture("weekly-resets-first", reply(fiveHour, weeklyFirst))
    for (group, reset, remainingIndex) in [(rows, fiveHourReset, 1), (weeklyFirstRows, weeklyFirstReset, 0)] {
        let atReset = Date(timeIntervalSince1970: Double(reset))
        let expected = [group[remainingIndex]]
        let incoming = UsageClient.codexReadings(after: .readings(group), previous: [], now: atReset)
        let retained = UsageClient.codexReadings(after: missingResult, previous: group, now: atReset)
        for actual in [incoming, retained] {
            assert(actual == expected && actual.allSatisfy { $0.isCurrent(at: atReset) && $0.percentageText(at: atReset) != "--" },
                   "Incoming and retained Codex readings should drop a window at its reset")
        }
        let configurations: [(URL?, [String])] = [(nil, []), (feed.url, ["Work"])]
        for (url, names) in configurations {
            let merged = UsageClient.mergedReadings(localClaude: [], localCodex: group, feed: [], feedURL: url,
                                                   feedAccountNames: names, now: atReset)
            assert(merged == expected && merged.allSatisfy { $0.isCurrent(at: atReset) && $0.percentageText(at: atReset) != "--" },
                   "Codex meters should drop a window at its reset without waiting for a poll")
        }
    }
    defaults.values["UsageFeedURL"] = feed.url.absoluteString
    let newerFeed = sample.replacingOccurrences(of: "2026-11-17T01:01:21Z", with: "2099-11-17T01:01:21Z")
    defaults.values["UsageFeedAccounts"] = "Work,Claude"
    await feed.poll(poller, body: newerFeed)
    assert(published.last.map(describe) == "Work 5h=7 Work=3 Claude 5h=100 Claude=52",
           "Work should precede Claude before local Codex loads")

    defaults.values["UsageFeedAccounts"] = "Work,cOdEx,Claude"
    await feed.poll(poller, body: newerFeed)
    assert(published.last.map(describe) == "Work 5h=7 Work=3 Codex=61 Claude 5h=100 Claude=52",
           "Mixed-case Codex should use its canonical label in the feed fallback")

    defaults.values.removeValue(forKey: "UsageFeedURL")
    await poller.beginCodexCheck(at: normal.path).value
    assert(published.last.map(describe) == "Claude=-- Codex 5h=24 Codex=67")
    try requireReaped(normal.pidFile)

    defaults.values["UsageFeedURL"] = feed.url.absoluteString
    await feed.poll(poller, body: newerFeed)
    let merged = published.last!
    assert(describe(merged) == "Work 5h=7 Work=3 Codex=61 Claude 5h=100 Claude=52",
           "A listed Codex must show the feed alone, never the earlier local reading: \(describe(merged))")
    assert(published.last == merged)

    defaults.values["UsageFeedAccounts"] = "Work,Claude"
    poller.publishFeedCheck()
    assert(published.last.map(describe) == "Work 5h=7 Work=3 Claude 5h=100 Claude=52",
           "Frozen local Codex survived after the feed covered it")
    await poller.beginCodexCheck(at: normal.path).value
    try requireReaped(normal.pidFile)
    assert(published.last.map(describe) == "Work 5h=7 Work=3 Claude 5h=100 Claude=52 Codex 5h=24 Codex=67",
           "Work should precede Claude and Codex after local Codex loads")
    defaults.values["UsageFeedAccounts"] = "Claude,Work"
    poller.publishFeedCheck()
    assert(published.last.map(describe) == "Claude 5h=100 Claude=52 Codex 5h=24 Codex=67 Work 5h=7 Work=3")
    await feed.poll(poller, body: newerFeed)
    await poller.beginCodexCheck(at: expired.path).value
    assert(published.last.map(describe) == "Claude 5h=100 Claude=52 Codex 5h=24 Codex=67 Work 5h=7 Work=3",
           "An expired reply should preserve still-current local Codex usage")
    try requireReaped(expired.pidFile)

    let nearReset = Date(timeIntervalSince1970: ceil(Date().timeIntervalSince1970) + 3)
    let shortWeekly = weekly.replacingOccurrences(of: String(weeklyReset), with: String(Int(nearReset.timeIntervalSince1970)))
    let shortLived = try fakeCodex("short-lived", lines: [reply(shortWeekly, "null")])
    defaults.values.removeValue(forKey: "UsageFeedURL")
    await poller.beginCodexCheck(at: shortLived.path).value
    try requireReaped(shortLived.pidFile)
    await poller.beginCodexCheck(at: missing).value
    assert(published.last.map(describe) == "Claude=-- Codex=67", "A failed CLI poll hid standalone Codex before reset")

    defaults.values["UsageFeedURL"] = feed.url.absoluteString
    defaults.values["UsageFeedAccounts"] = "Work"
    await feed.poll(poller, body: newerFeed)
    await poller.beginCodexCheck(at: missing).value
    assert(published.last.map(describe) == "Claude=-- Codex=67 Work 5h=7 Work=3",
           "A failed CLI poll hid unlisted local Codex before reset")

    try await Task.sleep(for: .seconds(max(0, nearReset.timeIntervalSinceNow)))
    poller.publishFeedCheck()
    assert(published.last.map(describe) == "Claude=-- Work 5h=7 Work=3",
           "Unlisted local Codex remained after reset before the next CLI poll")
    defaults.values.removeValue(forKey: "UsageFeedURL")
    poller.publishFeedCheck()
    assert(published.last.map(describe) == "Claude=--", "Standalone Codex remained after reset before the next CLI poll")
    await poller.beginCodexCheck(at: missing).value
    assert(published.last.map(describe) == "Claude=--", "A failed CLI poll restored expired standalone Codex")

    defaults.values["UsageFeedURL"] = feed.url.absoluteString
    await feed.poll(poller, body: newerFeed)
    await poller.beginCodexCheck(at: missing).value
    assert(published.last.map(describe) == "Claude=-- Work 5h=7 Work=3",
           "A failed CLI poll restored expired Codex alongside Work")

    defaults.values["UsageFeedAccounts"] = "Work,cOdEx,Claude"
    await feed.poll(poller, body: newerFeed)
    assert(published.last.map(describe) == "Work 5h=7 Work=3 Codex=61 Claude 5h=100 Claude=52")

    let pending = try fakeCodex("poller-stopped", then: "exec /bin/sleep 60")
    defaults.values["UsageFeedAccounts"] = "Work,Claude"
    let pendingTask = poller.beginCodexCheck(at: pending.path)
    try await waitForHandshake(pending.pidFile)
    poller.stop()
    await pendingTask.value
    try requireReaped(pending.pidFile)
    assert(published.last.map(describe) == "Work 5h=7 Work=3 Codex=61 Claude 5h=100 Claude=52")
    print("Codex polling -> configured order, canonical labels, retention until reset, expired fallback, and stop passed")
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
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try! await checkClaudeUsage(in: directory)
        try! await checkFeedPolling(in: directory)
        try! await checkLadderPolling(in: directory)
        try! await checkCodexPolling(in: directory)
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
            await UsageClient.antigravityOutput(at: path, run: OSAllocatedUnfairLock(initialState: Subprocess.Run()),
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

        let helperPID = scripts.appendingPathComponent("timed-out-helper.pid").path
        let helper = script("timed-out-helper.sh", "/bin/sleep 5 &\necho $! > '\(helperPID)'\nexit 0")
        let timedOutHelper = await output(helper, timeout: .seconds(1))
        for _ in 0..<10 where !childGone(helperPID) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        assert(timedOutHelper == nil && childGone(helperPID), "timed-out helper survived its exited wrapper")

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
        // Optional measured series: Ladder `[unixSeconds, usedPercent]` points decode, validate, survive the
        // cache round trip, and a feed without them is unchanged.
        let seriesNow = Date()
        let weekStart = seriesNow.addingTimeInterval(-3 * 86400).timeIntervalSince1970
        let seriesReset = UsageDate.format(seriesNow.addingTimeInterval(4 * 86400))
        let seriesJSON = """
        {"accounts":[
          {"family":"claude","key":"main","label":"Anthropic seat","source":"fixture","seven_day":
            {"used":30,"resets_at":"\(seriesReset)","series":[[\(weekStart + 7200),12.5],[\(weekStart + 3600),4],
              [\(weekStart + 10800),130],[\(weekStart + 14400),-3],[null,5],[1,2,3],"bad",[\(weekStart + 18000)]]}},
          {"family":"codex","key":"codex","source":"fixture","secondary":
            {"used":10,"resets_at":"\(seriesReset)","duration_mins":10080}}]}
        """
        let seriesFeed = try! JSONDecoder().decode(UsageFeed.self, from: Data(seriesJSON.utf8)).accounts
        let seriesWindow = seriesFeed.first?.windows?.first { $0.label == "week" }
        assert(seriesWindow?.series?.map { $0[0] } == [weekStart + 3600, weekStart + 7200, weekStart + 10800, weekStart + 14400],
               "Series must drop malformed points and sort oldest first: \(String(describing: seriesWindow?.series))")
        assert(seriesWindow?.series?.map { $0[1] } == [4, 12.5, 100, 0], "Series must clamp use to 0...100")
        let cached = try! JSONDecoder().decode(FeedAccount.self, from: JSONEncoder().encode(seriesFeed[0]))
        assert(cached.windows?.first { $0.label == "week" }?.series == seriesWindow?.series, "The cache must keep the series")
        let seriesReadings = UsageClient.feedReadings(from: seriesFeed, names: ["Anthropic seat", "Codex"])
        let weekly = seriesReadings.first { $0.isWeekly && $0.label == "Anthropic seat" }
        assert(weekly?.series?.count == 4 && weekly?.series?.first?.at == Date(timeIntervalSince1970: weekStart + 3600)
               && weekly?.series?.last?.used == 0, "The weekly reading must carry its series")
        assert(seriesReadings.filter { $0.label.hasPrefix("Codex") }.allSatisfy { $0.series == nil },
               "A window without a series stays without one")
        print("Feed series -> 4 valid points, sorted and clamped, preserved by the cache; windows without series unchanged")

        let strictFields = ["used": "10", "resets_at": "\"\(seriesReset)\"", "measured_at": "\"\(UsageDate.format(seriesNow))\"",
                            "duration_mins": "10080"]
        func codexWithSecondary(_ fields: [String: String]) -> [UsageReading] {
            let metadata = fields.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
            let payload = """
            {"accounts":[{"family":"codex","key":"codex","source":"fixture",
              "primary":{"used":4,"resets_at":"\(seriesReset)","duration_mins":300,"series":{"bad":true}},
              "secondary":{\(metadata),"series":[[\(weekStart + 3600),4],false,{"bad":true}]}}]}
            """
            return UsageClient.feedReadings(from: accounts(payload), names: ["Codex"])
        }
        let validWindows = codexWithSecondary(strictFields)
        assert(describe(validWindows) == "Codex 5h=4 Codex=10")
        assert(validWindows.first?.series == nil && validWindows.last?.series?.map(\.used) == [4],
               "Malformed series containers and entries must be isolated from their windows")
        for (key, malformed) in [("used", "\"bad\""), ("resets_at", "true"),
                                 ("measured_at", "42"), ("duration_mins", "\"bad\"")] {
            var fields = strictFields
            fields[key] = malformed
            assert(describe(codexWithSecondary(fields)) == "Codex 5h=4",
                   "Malformed \(key) must reject only the affected window")
        }
        var withoutDuration = strictFields
        withoutDuration.removeValue(forKey: "duration_mins")
        assert(describe(codexWithSecondary(withoutDuration)) == "Codex 5h=4 Codex=10",
               "An absent duration must still use the documented secondary window")
        print("PASS malformed Ladder window metadata rejects only that window; malformed series data keeps valid windows")

        // Optional account telemetry: verdict, headroom ratio, machine split and draw guard decode on their own,
        // survive the cache round trip, and a malformed piece never touches the windows.
        let telemetryReset = "2099-11-20T11:00:00Z"
        let machineWindow = """
        {"used":42.5,"tokens":9000000,"starts_at":"\(telemetryReset)","resets_at":"\(telemetryReset)",
         "machines":{"laptop":{"tokens":6000000,"share":0.667,"percent":28.3},"mini":{"tokens":3000000,"share":0.333,"percent":14.2}},
         "history":[{"starts_at":"\(telemetryReset)","resets_at":"\(telemetryReset)","used":55,"tokens":12000000},
                    {"used":"bad","tokens":1},{"used":31.5,"tokens":8000000.0}]}
        """
        func telemetryAccount(_ extra: String) -> FeedAccount {
            let json = """
            {"accounts":[{"family":"claude","key":"main","label":"Sample seat","source":"fixture",
              "seven_day":{"used":30,"resets_at":"\(telemetryReset)"},\(extra)}]}
            """
            return try! JSONDecoder().decode(UsageFeed.self, from: Data(json.utf8)).accounts[0]
        }
        let rich = telemetryAccount("""
            "verdict":"back_off","reason":"0.3 days ahead","r":0.62,"age_seconds":132.0,
            "machine_usage":{"seven_day":\(machineWindow),"five_hour":\(machineWindow)},
            "draw_guard":{"allowed":false,"need":null,"sweep":true,"sweep_hours":24,"five_hour_max":50.0,
              "reserve_for":["mini",7,"laptop"],"hours_left":16.17}
            """)
        let info = rich.telemetry
        assert(info?.verdict == "back_off" && info?.verdictTitle == "Back off" && info?.headroomRatio == 0.62
               && info?.ageSeconds == 132 && info?.reason == "0.3 days ahead", "Telemetry scalars must decode: \(String(describing: info))")
        let week = info?.machineUsage?.sevenDay
        assert(week?.used == 42.5 && week?.tokens == 9_000_000 && week?.machines.map(\.name) == ["laptop", "mini"]
               && week?.machines.first?.share == 0.667, "Machines must sort by share, largest first")
        assert(week?.history.map(\.used) == [55, 31.5] && week?.history.last?.tokens == 8_000_000,
               "A malformed past window is dropped alone and a decimal token count decodes")
        assert(info?.drawGuard?.allowed == false && info?.drawGuard?.sweep == true && info?.drawGuard?.reserveFor == ["mini", "laptop"]
               && info?.drawGuard?.hoursLeft == 16.17 && info?.drawGuard?.fiveHourMax == 50, "Draw guard must decode, dropping bad list items")
        let alias = telemetryAccount("\"spare_draw\":{\"allowed\":true,\"hours_left\":3}")
        assert(alias.telemetry?.drawGuard?.allowed == true && alias.telemetry?.drawGuard?.hoursLeft == 3,
               "The feed's alternate draw key must decode as the draw guard")
        let cachedTelemetry = try! JSONDecoder().decode(FeedAccount.self, from: JSONEncoder().encode(rich))
        assert(cachedTelemetry.telemetry == info, "The cache must keep the telemetry")
        let broken = telemetryAccount("""
            "verdict":7,"r":"bad","machine_usage":"bad","draw_guard":{"allowed":"yes"}
            """)
        assert(broken.windows?.first { $0.label == "week" }?.used == 30 && broken.telemetry?.machineUsage == nil
               && broken.telemetry?.drawGuard == nil && broken.telemetry?.headroomRatio == nil,
               "Malformed telemetry must leave the windows and the rest of the account intact")
        let bare = try! JSONDecoder().decode(UsageFeed.self, from: Data("""
            {"accounts":[{"family":"claude","key":"main","label":"Sample seat",
              "seven_day":{"used":30,"resets_at":"\(telemetryReset)"}}]}
            """.utf8)).accounts[0]
        assert(bare.telemetry == nil, "An account with no source, age or other telemetry carries none")
        assert(telemetryAccount("\"label2\":1").telemetry?.source == "fixture"
               && telemetryAccount("\"label2\":1").telemetry?.verdict == nil, "A source alone is kept without any verdict")
        let telemetryReadings = UsageClient.feedReadings(from: [rich], names: ["Sample seat"])
        assert(telemetryReadings.allSatisfy { $0.telemetry == info }, "Every reading of the account must carry its telemetry")
        print("PASS account telemetry decodes verdict, ratio, machine split and draw guard, round-trips the cache, and stays isolated from the windows")
        // v0.7.3 repairs: a non-string source never discards windows, out-of-range telemetry never reaches the cache,
        // and the cached age keeps counting from the moment it was received.
        for source in ["7", "true", "{\"a\":1}", "[1,2]"] {
            let payload = """
            {"accounts":[{"family":"codex","key":"codex","source":\(source),
              "primary":{"used":4,"resets_at":"\(telemetryReset)","duration_mins":300},
              "secondary":{"used":10,"resets_at":"\(telemetryReset)","duration_mins":10080}}]}
            """
            assert(describe(UsageClient.feedReadings(from: accounts(payload), names: ["Codex"])) == "Codex 5h=4 Codex=10",
                   "A non-string source (\(source)) must keep the account's valid windows")
        }
        let nullSource = """
        {"accounts":[{"family":"codex","key":"codex","source":null,
          "primary":{"used":4,"resets_at":"\(telemetryReset)","duration_mins":300}}]}
        """
        assert(!describe(UsageClient.feedReadings(from: accounts(nullSource), names: ["Codex"])).contains("5h=4"),
               "A null source is still no reading")
        let numericSource = try! JSONDecoder().decode(UsageFeed.self, from: Data("""
            {"accounts":[{"family":"claude","key":"main","label":"Sample seat","source":7,"age_seconds":42,
              "seven_day":{"used":30,"resets_at":"\(telemetryReset)"}}]}
            """.utf8)).accounts[0]
        assert(numericSource.windows?.first { $0.label == "week" }?.used == 30 && numericSource.telemetry?.ageSeconds == 42
               && numericSource.telemetry?.source == nil, "A numeric source keeps the windows and the age")
        let sourceAge = telemetryAccount("\"age_seconds\":42")
        assert(sourceAge.telemetry?.source == "fixture" && sourceAge.telemetry?.ageSeconds == 42 && sourceAge.telemetry?.hasDetail == true,
               "A source and an age alone are kept for the zoomed footer")
        let received = sourceAge.telemetry!.observedAt!
        let cachedAge = try! JSONDecoder().decode(FeedAccount.self, from: JSONEncoder().encode(sourceAge))
        assert(cachedAge.telemetry?.observedAt == received && cachedAge.telemetry?.age(at: received.addingTimeInterval(90)) == 132
               && cachedAge.telemetry?.age(at: received.addingTimeInterval(-90)) == 42,
               "The cached age counts up from its receipt and never runs backward")
        let noAgeFirst = telemetryAccount("\"verdict\":\"ok\"")
        let noAgeSecond = telemetryAccount("\"verdict\":\"ok\"")
        assert(noAgeFirst.telemetry?.observedAt == nil && noAgeFirst.telemetry == noAgeSecond.telemetry,
               "An account without age_seconds is not timestamped, so unchanged polls compare equal")
        let hugeAge = telemetryAccount("\"age_seconds\":9223372036854775807")
        assert(hugeAge.telemetry?.ageSeconds == nil && hugeAge.telemetry?.observedAt == nil,
               "Int.max age_seconds is rejected at decode")
        assert(AccountTelemetry(ageSeconds: Int.max, observedAt: received).age(at: received.addingTimeInterval(60)) == Int.max,
               "Direct Int.max age addition saturates instead of trapping")
        let derived = telemetryAccount("""
            "machine_usage":{"seven_day":{"used":40,"tokens":1000,"machines":{"laptop":{"tokens":500,"share":0.5}}}},
            "draw_guard":{"allowed":true,"reserve":150,"five_hour_max":120}
            """)
        let derivedLaptop = derived.telemetry?.machineUsage?.sevenDay?.machines.first
        assert(derivedLaptop?.share == 0.5 && derivedLaptop?.percent == 20,
               "A missing machine percent derives from share * window.used: \(String(describing: derivedLaptop))")
        assert(derived.telemetry?.drawGuard?.reserve == nil && derived.telemetry?.drawGuard?.fiveHourMax == nil,
               "Draw guard percentages above 105 are rejected")

        let hostile = telemetryAccount("""
            "r":1e308,"age_seconds":-5,
            "machine_usage":{"seven_day":{"used":1e20,"tokens":-1,
              "machines":{"a":{"tokens":1,"share":1e308,"percent":1e308},"b":{"tokens":2,"share":0.5},"c":{"tokens":3,"share":-1,"percent":5}},
              "history":[{"used":1e20,"tokens":1},{"used":100.1,"tokens":2},{"used":-3,"tokens":3},{"used":105.5,"tokens":4},
                         {"used":50,"tokens":5}]}},
            "draw_guard":{"allowed":true,"reserve":1e308,"hours_left":-1,"sweep_hours":2,"five_hour_max":1e20}
            """)
        let hostileWeek = hostile.telemetry?.machineUsage?.sevenDay
        assert(hostile.windows?.first { $0.label == "week" }?.used == 30 && hostile.telemetry?.headroomRatio == nil
               && hostile.telemetry?.ageSeconds == nil, "Out-of-range scalars are dropped, the windows stay")
        assert(hostileWeek?.used == nil && hostileWeek?.tokens == 0 && hostileWeek?.machines.map(\.name) == ["b"]
               && hostileWeek?.machines.first?.percent == nil && hostileWeek?.history.map(\.used) == [100, 50],
               "Only valid shares and past windows survive, and missing window usage omits machine percent: \(String(describing: hostileWeek))")
        let hostileGuard = hostile.telemetry?.drawGuard
        assert(hostileGuard?.reserve == nil && hostileGuard?.hoursLeft == nil && hostileGuard?.fiveHourMax == nil
               && hostileGuard?.sweepHours == 2, "Draw guard measures must be finite and non-negative")
        let cacheDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("hostile-cache", isDirectory: true)
        let cacheFile = cacheDirectory.appendingPathComponent("last-feed.json")
        let cacheEndpoint = URL(string: "https://example.invalid/api/usage")!
        _ = FeedCache(file: cacheFile).save(accounts: [hostile, rich], spark: nil, for: cacheEndpoint)
        let reloaded = FeedCache(file: cacheFile).load(for: cacheEndpoint)
        assert(reloaded?.accounts.count == 2 && reloaded?.accounts.first?.telemetry == hostile.telemetry,
               "A feed with hostile numbers must still be saved to the cache")

        let sparkTime = UsageDate.format(Date())
        let wildSpark = try! JSONDecoder().decode(SparkStatus.self, from: Data("""
            {"reachable":true,"models":["m"],"tps":1e20,"checked_at":"\(sparkTime)","running":9223372036854775807,
             "waiting":9223372036854775807,"lanes_total":1e20,"lanes_ours":-3}
            """.utf8))
        assert(wildSpark.tps == nil && wildSpark.running == 100_000 && wildSpark.waiting == 100_000
               && wildSpark.lanesTotal == 100_000 && wildSpark.lanesOurs == 0, "Spark counts clamp and an absurd speed drops")
        let wildLanes = SparkLanes(wildSpark, setting: 0, running: Int.max)
        assert(wildLanes.lit == 12 && wildLanes.extraWaiting == 100_000 + 99_988, "Lane math cannot overflow: \(wildLanes)")
        let staleSpark = try! JSONDecoder().decode(SparkStatus.self, from: Data("""
            {"reachable":true,"models":["m"],"tps":30,"checked_at":"\(UsageDate.format(Date().addingTimeInterval(-400)))",
             "running":3,"waiting":5,"lanes_total":6}
            """.utf8))
        let staleLanes = SparkLanes(staleSpark.normalized(at: Date()), setting: 0)
        assert(staleLanes.lit == 0 && staleLanes.extraWaiting == 0 && staleSpark.staleAt != nil && staleSpark.reachable,
               "A stale Spark shows no busy lanes and no queue")
        _ = try! JSONEncoder().encode(FeedCache.Snapshot(endpoint: Data(), accounts: [hostile], spark: wildSpark))
        print("PASS non-string source keeps windows; hostile telemetry and Spark numbers are dropped or clamped, never trap, and cache; cached age counts up; stale Spark clears")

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
"$temp_dir/check" "$temp_dir"
