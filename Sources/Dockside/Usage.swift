import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import os

struct BankedReset: Codable, Equatable {
    let kind: String
    let title: String
    let expiresAt: Date

    private enum CodingKeys: String, CodingKey { case kind, title, expiresAt }

    init(kind: String, title: String, expiresAt: Date) {
        self.kind = kind
        self.title = title
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        let expiry = try container.decode(String.self, forKey: .expiresAt)
        guard let date = UsageDate.parse(expiry) else {
            throw DecodingError.dataCorruptedError(forKey: .expiresAt, in: container,
                                                   debugDescription: "Expected an ISO 8601 expiry date")
        }
        expiresAt = date
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(title, forKey: .title)
        try container.encode(UsageDate.format(expiresAt), forKey: .expiresAt)
    }

    var expiryDateText: String { expiresAt.formatted(.dateTime.month(.abbreviated).day()) }

    var expiryLine: String { "\(title) · expires \(expiryDateText)" }
}

/// One measured point of a usage window: when it was read and how much of the window was used (0...100).
struct UsageSamplePoint: Codable, Equatable {
    let at: Date
    let used: Double

    /// Feed entries of `[unixSeconds, usedPercent]`: drops malformed or non-finite entries, clamps use to
    /// 0...100 and sorts oldest first. Returns nil when nothing valid is left.
    static func sanitized(_ raw: [[Double]]?) -> [[Double]]? {
        let valid = (raw ?? []).compactMap { entry -> [Double]? in
            guard entry.count == 2, entry[0].isFinite, entry[1].isFinite, entry[0] > 946_684_800, entry[0] < 4_000_000_000
            else { return nil }
            return [entry[0], min(100, max(0, entry[1]))]
        }.sorted { $0[0] < $1[0] }
        return valid.isEmpty ? nil : valid
    }

    static func points(_ raw: [[Double]]?) -> [UsageSamplePoint]? {
        sanitized(raw)?.map { UsageSamplePoint(at: Date(timeIntervalSince1970: $0[0]), used: $0[1]) }
    }
}

struct UsageReading: Equatable {
    enum Provider: Equatable {
        case claude
        case codex
        case gemini
        case grok
        case deepseek
        case openrouter
        /// Any other feed account; `colorHex` is the optional "#RRGGBB" the feed gave it.
        case feed(colorHex: String?)
    }

    let label: String
    let provider: Provider
    let duration: TimeInterval?
    let used: Double?
    let resetsAt: Date?
    let observedAt: Date?
    let stateIsOK: Bool
    /// Rows the hover card keeps and the bubble row and compact view skip.
    let hoverOnly: Bool
    /// Names the account a reading belongs to, apart from its label, so a Fable reading finds its own weekly meter.
    let account: String?
    /// True when the source identifies this as the weekly window.
    let isWeekly: Bool
    /// The account's banked resets, when supplied by the source.
    let bankedResets: [BankedReset]?
    let isAnthropicFeedAccount: Bool
    /// Measured points of this window the feed supplied, oldest first; nil when the feed sent none.
    let series: [UsageSamplePoint]?
    /// Optional feed detail for the account (verdict, machines, draw guard); nil when the feed sent none.
    let telemetry: AccountTelemetry?
    /// True when the reading came from the usage feed rather than this Mac's own pollers.
    private(set) var isFromFeed = false

    func markedFromFeed() -> UsageReading {
        var copy = self
        copy.isFromFeed = true
        return copy
    }

    init(label: String, provider: Provider, duration: TimeInterval?, used: Double?,
         resetsAt: Date?, observedAt: Date?, stateIsOK: Bool, hoverOnly: Bool = false,
         account: String? = nil, isWeekly: Bool = false, bankedResets: [BankedReset]? = nil,
         isAnthropicFeedAccount: Bool = false, series: [UsageSamplePoint]? = nil,
         telemetry: AccountTelemetry? = nil) {
        self.label = label
        self.provider = provider
        self.duration = duration
        self.used = used.flatMap { (0...100).contains($0) ? $0 : nil }
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.stateIsOK = stateIsOK
        self.hoverOnly = hoverOnly
        self.account = account
        self.isWeekly = isWeekly
        self.bankedResets = bankedResets
        self.isAnthropicFeedAccount = isAnthropicFeedAccount
        self.series = series?.isEmpty == true ? nil : series
        self.telemetry = telemetry
    }

    /// The provider whose service color fills this reading's bar: every Anthropic seat uses Claude's,
    /// while `provider` keeps the seat's own color for its icon.
    var barProvider: Provider { isAnthropicFeedAccount ? .claude : provider }

    func availableResets(at now: Date) -> [BankedReset] {
        (bankedResets ?? []).filter { $0.expiresAt > now }
    }

    /// An identified account with no duration has an empty placeholder.
    var isFiveHour: Bool {
        guard !isWeekly else { return false }
        if let duration { return duration == 5 * 3600 }
        return account == nil && label.hasSuffix(" 5h")
    }

    func isCurrent(at now: Date = Date()) -> Bool {
        guard stateIsOK, let used, used.isFinite, let resetsAt, resetsAt > now,
              observedAt != nil else { return false }
        return true
    }

    func share(at now: Date = Date()) -> Double? {
        guard isCurrent(at: now), let used else { return nil }
        return min(max(used / 100, 0), 1)
    }

    func pace(at now: Date = Date()) -> Double? {
        guard isCurrent(at: now), let resetsAt, let duration, duration > 0 else { return nil }
        return min(max(1 - resetsAt.timeIntervalSince(now) / duration, 0), 1)
    }

    func percentageText(at now: Date = Date()) -> String {
        guard isCurrent(at: now), let used else { return "--" }
        return String(format: "%.0f%%", locale: .current, used)
    }

    func resetLine(at now: Date = Date()) -> String? {
        guard isCurrent(at: now), let resetsAt else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0, let roundedMinutes = Int(exactly: (remaining / 60).rounded(.towardZero)) else { return nil }
        let minutes = max(1, roundedMinutes)
        let days = minutes / (24 * 60)
        let hours = minutes % (24 * 60) / 60
        let remainder = minutes % 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(remainder)m" }
        return "\(remainder)m"
    }

    func verdictLine(at now: Date = Date()) -> String? {
        guard isCurrent(at: now), let used, let pace = pace(at: now) else { return nil }
        let delta = Int(abs((used - pace * 100).rounded()))
        if delta == 0 { return "on pace" }
        let direction = used >= pace * 100 ? "over" : "under"
        return "\(delta)% \(direction) pace"
    }

    static func empty(_ label: String, provider: Provider, duration: TimeInterval? = nil,
                      account: String? = nil, bankedResets: [BankedReset]? = nil,
                      isAnthropicFeedAccount: Bool = false, telemetry: AccountTelemetry? = nil) -> UsageReading {
        UsageReading(label: label, provider: provider, duration: duration, used: nil,
                     resetsAt: nil, observedAt: nil, stateIsOK: false, account: account, bankedResets: bankedResets,
                     isAnthropicFeedAccount: isAnthropicFeedAccount, telemetry: telemetry)
    }
}

@MainActor
final class UsagePoller {
    private let onReadings: ([UsageReading]) -> Void
    private let onSpark: (SparkStatus?) -> Void
    private let defaults: UserDefaults
    private let feedCache: FeedCache
    private let codexPath: String?
    private let antigravityPath: String?
    private var settingsTimer: Timer?
    private var claudeTimer: Timer?
    private var feedTimer: Timer?
    private var codexTimer: Timer?
    private var antigravityTimer: Timer?
    private var claudeTask: Task<Void, Never>?
    private var feedTask: Task<Void, Never>?
    private var codexTask: Task<Void, Never>?
    private var antigravityTask: Task<Void, Never>?
    private var claudeCache: ClaudeDesktopUsageCache
    private var claudeReadings: [UsageReading]
    private var feedReadings: [UsageReading] = []
    private var lastFeedURL: URL?
    private var lastFeedSnapshot: FeedCache.Snapshot?
    private var lastSparkURL: URL?
    private var feedSpark: SparkStatus?
    private var lastPublishedSpark: SparkStatus?
    private lazy var sparkPoller = SparkPoller(defaults: defaults) { [weak self] status in
        guard let self, let url = lastSparkURL, url == UsageClient.independentSparkURL(in: defaults) else { return }
        publishSpark(status)
    }
    private var codexReadings: [UsageReading] = []
    private var antigravityReadings: [UsageReading] = []
    private var lastPublished: [UsageReading]?
    private var settings: DocksideSettings { DocksideSettings(defaults: defaults) }

    private static let emptyClaude = [
        UsageReading.empty("Claude", provider: .claude, duration: 7 * 86400, account: UsageClient.claudeAccount)
    ]

    init(defaults: UserDefaults = .standard,
         claudeCacheDirectory: URL = ClaudeDesktopUsageCache.defaultDirectory,
         feedCacheURL: URL = FeedCache.defaultURL, codexPath: String? = nil, antigravityPath: String? = nil,
         onSpark: @escaping (SparkStatus?) -> Void = { _ in },
         onReadings: @escaping ([UsageReading]) -> Void) {
        self.defaults = defaults
        self.onReadings = onReadings
        self.onSpark = onSpark
        feedCache = FeedCache(file: feedCacheURL)
        self.codexPath = codexPath
        self.antigravityPath = antigravityPath
        claudeCache = ClaudeDesktopUsageCache(directory: claudeCacheDirectory,
                                              organizationID: UsageClient.claudeOrganizationID(in: defaults))
        claudeReadings = Self.emptyClaude
    }

    func start() {
        guard settingsTimer == nil else { return }
        settingsTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.synchronizePolling() }
        }
        synchronizePolling()
    }

    func reloadSettings() {
        guard settingsTimer != nil else { return }
        if claudeCache.organizationID != UsageClient.claudeOrganizationID(in: defaults) {
            Self.cancel(timer: &claudeTimer, task: &claudeTask)
            claudeCache = ClaudeDesktopUsageCache(directory: claudeCache.directory,
                                                  organizationID: UsageClient.claudeOrganizationID(in: defaults))
            claudeReadings = Self.emptyClaude
        }
        synchronizePolling()
    }

    func stop() {
        settingsTimer?.invalidate()
        settingsTimer = nil
        Self.cancel(timer: &claudeTimer, task: &claudeTask)
        Self.cancel(timer: &feedTimer, task: &feedTask)
        Self.cancel(timer: &codexTimer, task: &codexTask)
        Self.cancel(timer: &antigravityTimer, task: &antigravityTask)
        sparkPoller.stop()
        lastSparkURL = nil
        publishSpark(nil)
    }

    private static func cancel(timer: inout Timer?, task: inout Task<Void, Never>?) {
        timer?.invalidate()
        timer = nil
        task?.cancel()
        task = nil
    }

    private func synchronizePolling() {
        synchronizeSources()
        let url = lastFeedURL
        let names = UsageClient.feedAccountNames(in: defaults)
        let sparkURL = settings.enabled(.spark) ? UsageClient.independentSparkURL(in: defaults) : nil
        if lastSparkURL != sparkURL {
            sparkPoller.stop()
            let previous = lastSparkURL
            lastSparkURL = sparkURL
            if sparkURL == nil, let previous, previous == url {
                feedSpark = feedSpark ?? lastPublishedSpark
            }
            if sparkURL != nil || feedSpark == nil { publishSpark(nil) }
            if sparkURL != nil { sparkPoller.start() }
        }
        publish()
        if sparkURL == nil { publishSpark(feedSpark) }
        if url != nil && feedTimer?.isValid != true { fetchFeed() }

        if !settings.accountEnabled("claude") || UsageClient.feedCoversClaude(url: url, names: names) {
            Self.cancel(timer: &claudeTimer, task: &claudeTask)
        } else if claudeTimer?.isValid != true {
            fetchClaude()
        }
        if !settings.accountEnabled("codex") || UsageClient.feedCoversCodex(url: url, names: names) {
            Self.cancel(timer: &codexTimer, task: &codexTask)
        } else if codexTimer?.isValid != true {
            fetchCodex()
        }
        if !settings.accountEnabled("gemini") || UsageClient.feedCoversAntigravity(url: url, names: names) {
            Self.cancel(timer: &antigravityTimer, task: &antigravityTask)
        } else if antigravityTimer?.isValid != true {
            fetchAntigravity()
        }
    }

    private func fetchClaude() {
        guard settings.accountEnabled("claude"), claudeTask == nil, !UsageClient.feedCoversClaude(url: UsageClient.feedURL(in: defaults),
                                                               names: UsageClient.feedAccountNames(in: defaults)) else { return }
        let organizationID = UsageClient.claudeOrganizationID(in: defaults)
        let organizationChanged = claudeCache.organizationID != organizationID
        if organizationChanged {
            claudeCache = ClaudeDesktopUsageCache(directory: claudeCache.directory, organizationID: organizationID)
            claudeReadings = Self.emptyClaude
        }
        claudeTask = Task { [claudeCache] in
            let result = await UsageClient.fetchClaude(cache: claudeCache)
            guard !Task.isCancelled else { return }
            claudeTask = nil
            guard !UsageClient.feedCoversClaude(url: UsageClient.feedURL(in: defaults),
                                               names: UsageClient.feedAccountNames(in: defaults)) else { return }
            guard UsageClient.claudeOrganizationID(in: defaults) == organizationID else {
                fetchClaude()
                return
            }
            claudeReadings = UsageClient.claudeReadings(after: result, previous: claudeReadings)
            claudeTimer?.invalidate()
            claudeTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchClaude() }
            }
            publish()
        }
        if organizationChanged { publish() }
    }

    private func fetchFeed() {
        guard feedTask == nil else { return }
        synchronizeSources()
        publish()
        guard let url = lastFeedURL else { return }
        feedTask = Task {
            let feed = await UsageClient.fetchFeed(from: url)
            guard !Task.isCancelled else { return }
            feedTask = nil
            guard UsageClient.feedURL(in: defaults) == url, lastFeedURL == url else {
                fetchFeed()
                return
            }
            let names = UsageClient.feedAccountNames(in: defaults)
            feedReadings = UsageClient.feedReadings(after: feed?.accounts, previous: feedReadings, names: names)
            var spark = feed?.spark
            spark?.source = url.absoluteString
            feedSpark = SparkStatus.updated(after: spark, previous: feedSpark)
            if let feed, !feed.accounts.isEmpty || feed.spark != nil {
                let cached = lastFeedSnapshot?.accounts ?? []
                let accounts = feed.accounts.isEmpty ? cached
                    : UsageClient.lastGoodAccounts(after: feed.accounts, previous: cached)
                lastFeedSnapshot = feedCache.save(accounts: accounts, spark: feedSpark, for: url)
            }
            if UsageClient.independentSparkURL(in: defaults) == nil { publishSpark(feedSpark) }
            feedTimer?.invalidate()
            feedTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchFeed() }
            }
            publish()
        }
    }

    private func fetchCodex(at path: String? = nil) {
        guard settings.accountEnabled("codex"), codexTask == nil, !UsageClient.feedCoversCodex(url: UsageClient.feedURL(in: defaults),
                                                             names: UsageClient.feedAccountNames(in: defaults)) else { return }
        codexTask = Task {
            let result = await UsageClient.fetchCodex(at: path ?? codexPath)
            guard !Task.isCancelled else { return }
            codexTask = nil
            guard !UsageClient.feedCoversCodex(url: UsageClient.feedURL(in: defaults),
                                              names: UsageClient.feedAccountNames(in: defaults)) else { return }
            codexReadings = UsageClient.codexReadings(after: result, previous: codexReadings)
            codexTimer?.invalidate()
            codexTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchCodex() }
            }
            publish()
        }
    }

    private func fetchAntigravity(at path: String? = nil) {
        guard settings.accountEnabled("gemini"), antigravityTask == nil, !UsageClient.feedCoversAntigravity(url: UsageClient.feedURL(in: defaults),
                                                                         names: UsageClient.feedAccountNames(in: defaults)) else { return }
        antigravityTask = Task {
            let result = await UsageClient.fetchAntigravity(at: path ?? antigravityPath, defaults: defaults)
            guard !Task.isCancelled else { return }
            antigravityTask = nil
            guard !UsageClient.feedCoversAntigravity(url: UsageClient.feedURL(in: defaults),
                                                    names: UsageClient.feedAccountNames(in: defaults)) else { return }
            antigravityReadings = UsageClient.antigravityReadings(after: result, previous: antigravityReadings)
            antigravityTimer?.invalidate()
            antigravityTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchAntigravity() }
            }
            publish()
        }
    }

    /// Applies feed URL and account-list changes to the held readings: a new URL restores its cached
    /// snapshot, and local readings for accounts the feed now covers are dropped.
    private func synchronizeSources() {
        let feedURL = UsageClient.feedURL(in: defaults)
        let names = UsageClient.feedAccountNames(in: defaults)
        if lastFeedURL != feedURL {
            Self.cancel(timer: &feedTimer, task: &feedTask)
            lastFeedURL = feedURL
            lastFeedSnapshot = feedURL.flatMap { feedCache.load(for: $0) }
            feedReadings = UsageClient.feedReadings(from: lastFeedSnapshot?.accounts ?? [], names: names)
            var cached = lastFeedSnapshot?.spark
            cached?.source = feedURL?.absoluteString
            feedSpark = SparkStatus.updated(after: cached, previous: nil)
            if lastSparkURL == nil && UsageClient.independentSparkURL(in: defaults) == nil { publishSpark(feedSpark) }
        }
        feedReadings = UsageClient.configuredFeedReadings(feedReadings, names: names)
        if UsageClient.feedCoversClaude(url: feedURL, names: names) { claudeReadings = Self.emptyClaude }
        if UsageClient.feedCoversCodex(url: feedURL, names: names) { codexReadings = [] }
        if UsageClient.feedCoversAntigravity(url: feedURL, names: names) { antigravityReadings = [] }
    }

    private func publish() {
        let feedURL = UsageClient.feedURL(in: defaults)
        let readings = UsageClient.mergedReadings(localClaude: claudeReadings, localCodex: codexReadings, feed: feedReadings,
                                                  feedURL: feedURL,
                                                  feedAccountNames: UsageClient.feedAccountNames(in: defaults))
            + antigravityReadings
        let displayed = settings.displayedReadings(readings)
        guard lastPublished != displayed else { return }
        lastPublished = displayed
        onReadings(displayed)
    }

    private func publishSpark(_ status: SparkStatus?) {
        let displayed = settings.enabled(.spark) ? status : nil
        guard lastPublishedSpark != displayed else { return }
        lastPublishedSpark = displayed
        onSpark(displayed)
    }
}

struct SparkStatus: Codable, Equatable {
    enum Phase: String, Codable, Equatable {
        case decoding, mixed, prefilling, idle

        var label: String {
            switch self {
            case .decoding: return "Decoding"
            case .mixed: return "Prefill-throttled"
            case .prefilling: return "Prefilling"
            case .idle: return "Idle"
            }
        }
    }

    private(set) var reachable: Bool
    private(set) var models: [String]
    private(set) var tps: Double?
    private(set) var tpsAt: Date?
    private(set) var decodeTps: Double?
    private(set) var prefillTps: Double?
    private(set) var phase: Phase?
    private(set) var decodeAt: Date?
    private(set) var laneTps: Double?
    private(set) var activeAvgTps: Double?
    private(set) var activeAvgLaneTps: Double?
    private(set) var activeSamples: Int?
    /// The averaging window, which may be days long or a fraction of a second over a whole one.
    private(set) var activeWindowSeconds: Double?
    private(set) var lastActiveAvgTps: Double?
    private(set) var lastActiveAvgLaneTps: Double?
    private(set) var lastActiveAt: Date?
    /// Window averages split by whether prefill ran beside decoding: clean is decode alone, mixed is both.
    private(set) var cleanAvgTps: Double?
    private(set) var cleanAvgLaneTps: Double?
    private(set) var cleanSamples: Int?
    private(set) var mixedAvgTps: Double?
    private(set) var mixedAvgLaneTps: Double?
    private(set) var mixedSamples: Int?
    private(set) var mixedAvgPrefillTps: Double?
    private(set) var prefillAvgTps: Double?
    private(set) var prefillSamples: Int?
    private(set) var prefillSharePct: Int?
    private(set) var lastCleanAvgTps: Double?
    private(set) var lastCleanAt: Date?
    private(set) var waitingPromptTokens: Int?
    /// True when the reply carried any active-decode key, even as an explicit null: that Ladder is the authority on
    /// averages, so Dockside computes none. Only an older Ladder, which sends none of the keys, is averaged here.
    private(set) var hasActiveDecodeFields = false
    /// The endpoint this reading was fetched from. Kept in memory only, so the chart never joins two sources.
    var source: String?
    /// The reading is old or the usage fetch failed, which says nothing about whether Spark itself is reachable.
    private(set) var usageStale = false
    /// The kind of speed `tps` and the averages came from, carried through replies that cannot tell.
    private var speedKind: Measurement?
    /// The speed keys a reply carried, even as null. What it answered is never filled in from an earlier reply.
    private var declared: Set<CodingKeys> = []
    private(set) var speedTimes = SpeedTimes()

    /// What an older Ladder's speed times have shown. It travels with the status and the feed cache, so hiding Spark
    /// or restarting never turns a speed first seen idle into a decoding one.
    struct SpeedTimes: Codable, Equatable {
        /// The newest one reported with no lane running: nothing up to it is a decoding reading.
        var idle: Date?
        /// The newest one accepted as a decoding reading, which dates the plotted average.
        var decoded: Date?

        mutating func merge(_ other: SpeedTimes) {
            idle = [idle, other.idle].compactMap { $0 }.max()
            decoded = [decoded, other.decoded].compactMap { $0 }.max()
        }
    }
    /// The carried last average was taken from a window verified to hold only prefill-throttled samples.
    private var carriedAllMixed = false
    private(set) var running: Int
    private(set) var waiting: Int
    private var reportedLanesTotal: Int?
    private var reportedLanesOurs: Int?
    let checkedAt: Date?
    private(set) var idleSince: Date?
    var lanesTotal: Int { reportedLanesTotal ?? 4 }
    var lanesOurs: Int { reportedLanesOurs ?? 0 }

    /// A successful reading older than this no longer counts as live.
    static let staleAfter: TimeInterval = 180
    static let speedSampleAge: ClosedRange<TimeInterval> = -30...60
    /// Counts and speeds past these are not Spark readings; counts clamp, a speed is dropped.
    static let maxCount = 100_000
    static let speedBounds: ClosedRange<Double> = 0...1_000_000
    /// Prompt tokens past this are not a queue a Spark can hold; the figure is dropped.
    static let tokenBounds: ClosedRange<Double> = 0...1e12
    /// Sample totals cover every reading in the window, so they run far past a lane count.
    static let maxSamples = 1_000_000_000
    static let windowBounds: ClosedRange<Double> = 0...1e9

    /// A count clamped to 0...`limit`; a whole number too big for an Int or a decimal still clamps.
    private static func count(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys,
                              limit: Int = maxCount) -> Int? {
        if let value = try? container.decodeIfPresent(Int.self, forKey: key) { return min(limit, max(0, value)) }
        guard let value = try? container.decodeIfPresent(Double.self, forKey: key) else { return nil }
        guard value.isFinite else { return nil }
        return Int(min(Double(limit), max(0, value.rounded())))
    }

    private static func speed(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys,
                              positiveOnly: Bool = false) -> Double? {
        (try? container.decodeIfPresent(Double.self, forKey: key)).flatMap {
            $0.isFinite && Self.speedBounds.contains($0) && (!positiveOnly || $0 > 0) ? $0 : nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case reachable, models, tps, running, waiting, phase
        case tpsAt = "tps_at", lanesTotal = "lanes_total", lanesOurs = "lanes_ours", checkedAt = "checked_at"
        case decodeTps = "decode_tps", prefillTps = "prefill_tps", decodeAt = "decode_at"
        case laneTps = "lane_tps", activeAvgTps = "active_avg_tps", activeAvgLaneTps = "active_avg_lane_tps"
        case activeSamples = "active_samples", activeWindowSeconds = "active_window_s"
        case lastActiveAvgTps = "last_active_avg_tps", lastActiveAvgLaneTps = "last_active_avg_lane_tps"
        case lastActiveAt = "last_active_at"
        case cleanAvgTps = "clean_avg_tps", cleanAvgLaneTps = "clean_avg_lane_tps", cleanSamples = "clean_samples"
        case mixedAvgTps = "mixed_avg_tps", mixedAvgLaneTps = "mixed_avg_lane_tps", mixedSamples = "mixed_samples"
        case mixedAvgPrefillTps = "mixed_avg_prefill_tps", prefillAvgTps = "prefill_avg_tps"
        case prefillSamples = "prefill_samples", prefillSharePct = "prefill_share_pct"
        case lastCleanAvgTps = "last_clean_avg_tps", lastCleanAt = "last_clean_at"
        case waitingPromptTokens = "waiting_prompt_tokens"
        // Dockside's own, written only to the feed cache.
        case usageStale = "dockside_usage_stale", speedKind = "dockside_speed_kind"
        case carriedAllMixed = "dockside_all_mixed", speedTimes = "dockside_speed_times"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try container.decode(Bool.self, forKey: .reachable)
        models = try container.decodeIfPresent([String].self, forKey: .models) ?? []
        tps = Self.speed(container, .tps)
        tpsAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .tpsAt))
        decodeTps = Self.speed(container, .decodeTps)
        prefillTps = Self.speed(container, .prefillTps)
        phase = (try? container.decodeIfPresent(String.self, forKey: .phase)).flatMap { Phase(rawValue: $0.lowercased()) }
        decodeAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .decodeAt))
        laneTps = Self.speed(container, .laneTps, positiveOnly: true)
        activeAvgTps = Self.speed(container, .activeAvgTps, positiveOnly: true)
        activeAvgLaneTps = Self.speed(container, .activeAvgLaneTps, positiveOnly: true)
        activeSamples = Self.count(container, .activeSamples, limit: Self.maxSamples)
        activeWindowSeconds = (try? container.decodeIfPresent(Double.self, forKey: .activeWindowSeconds)).flatMap {
            $0 > 0 && Self.windowBounds.contains($0) ? $0 : nil
        }
        running = Self.count(container, .running) ?? 0
        waiting = Self.count(container, .waiting) ?? 0
        reportedLanesTotal = Self.count(container, .lanesTotal)
        reportedLanesOurs = Self.count(container, .lanesOurs)
        checkedAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .checkedAt))
        lastActiveAvgTps = Self.speed(container, .lastActiveAvgTps, positiveOnly: true)
        lastActiveAvgLaneTps = Self.speed(container, .lastActiveAvgLaneTps, positiveOnly: true)
        lastActiveAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .lastActiveAt))
        cleanAvgTps = Self.speed(container, .cleanAvgTps, positiveOnly: true)
        cleanAvgLaneTps = Self.speed(container, .cleanAvgLaneTps, positiveOnly: true)
        cleanSamples = Self.count(container, .cleanSamples, limit: Self.maxSamples)
        mixedAvgTps = Self.speed(container, .mixedAvgTps, positiveOnly: true)
        mixedAvgLaneTps = Self.speed(container, .mixedAvgLaneTps, positiveOnly: true)
        mixedSamples = Self.count(container, .mixedSamples, limit: Self.maxSamples)
        mixedAvgPrefillTps = Self.speed(container, .mixedAvgPrefillTps, positiveOnly: true)
        prefillAvgTps = Self.speed(container, .prefillAvgTps, positiveOnly: true)
        prefillSamples = Self.count(container, .prefillSamples, limit: Self.maxSamples)
        prefillSharePct = (try? container.decodeIfPresent(Double.self, forKey: .prefillSharePct)).flatMap {
            (0...100).contains($0) ? Int($0.rounded()) : nil
        }
        lastCleanAvgTps = Self.speed(container, .lastCleanAvgTps, positiveOnly: true)
        lastCleanAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .lastCleanAt))
        waitingPromptTokens = (try? container.decodeIfPresent(Double.self, forKey: .waitingPromptTokens)).flatMap {
            Self.tokenBounds.contains($0) ? Int($0.rounded()) : nil
        }
        hasActiveDecodeFields = [.decodeTps, .prefillTps, .phase, .decodeAt, .laneTps, .activeAvgTps, .activeSamples,
                                 .lastActiveAvgTps, .lastActiveAt, .cleanAvgTps, .lastCleanAvgTps]
            .contains { container.contains($0) }
        // A window average stands on a positive sample count; without one it is never shown, kept or restored.
        if (activeSamples ?? 0) == 0 { (activeAvgTps, activeAvgLaneTps) = (nil, nil) }
        if (cleanSamples ?? 0) == 0 { (cleanAvgTps, cleanAvgLaneTps) = (nil, nil) }
        if (mixedSamples ?? 0) == 0 { (mixedAvgTps, mixedAvgLaneTps, mixedAvgPrefillTps) = (nil, nil, nil) }
        if (prefillSamples ?? 0) == 0 { prefillAvgTps = nil }
        usageStale = (try? container.decodeIfPresent(Bool.self, forKey: .usageStale)) ?? false
        speedKind = (try? container.decodeIfPresent(String.self, forKey: .speedKind)).flatMap { Measurement(rawValue: $0) }
        carriedAllMixed = (try? container.decodeIfPresent(Bool.self, forKey: .carriedAllMixed)) ?? false
        speedTimes = (try? container.decodeIfPresent(SpeedTimes.self, forKey: .speedTimes)) ?? SpeedTimes()
        declared = Set([.tps, .lastCleanAvgTps, .lastActiveAvgTps].filter { container.contains($0) })
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reachable, forKey: .reachable)
        try container.encode(models, forKey: .models)
        // A speed answered with null stays answered through the cache.
        func encodeSpeed(_ value: Double?, _ key: CodingKeys) throws {
            if value != nil || declared.contains(key) { try container.encode(value, forKey: key) }
        }
        try encodeSpeed(tps, .tps)
        try container.encodeIfPresent(tpsAt.map(UsageDate.format), forKey: .tpsAt)
        // An explicit null keeps a cached reading from being taken for an older Ladder's.
        if hasActiveDecodeFields { try container.encode(decodeTps, forKey: .decodeTps) }
        try container.encodeIfPresent(prefillTps, forKey: .prefillTps)
        try container.encodeIfPresent(phase?.rawValue, forKey: .phase)
        try container.encodeIfPresent(decodeAt.map(UsageDate.format), forKey: .decodeAt)
        try container.encodeIfPresent(laneTps, forKey: .laneTps)
        try container.encodeIfPresent(activeAvgTps, forKey: .activeAvgTps)
        try container.encodeIfPresent(activeAvgLaneTps, forKey: .activeAvgLaneTps)
        try container.encodeIfPresent(activeSamples, forKey: .activeSamples)
        try container.encodeIfPresent(activeWindowSeconds, forKey: .activeWindowSeconds)
        try encodeSpeed(lastActiveAvgTps, .lastActiveAvgTps)
        try container.encodeIfPresent(lastActiveAvgLaneTps, forKey: .lastActiveAvgLaneTps)
        try container.encodeIfPresent(lastActiveAt.map(UsageDate.format), forKey: .lastActiveAt)
        try container.encodeIfPresent(cleanAvgTps, forKey: .cleanAvgTps)
        try container.encodeIfPresent(cleanAvgLaneTps, forKey: .cleanAvgLaneTps)
        try container.encodeIfPresent(cleanSamples, forKey: .cleanSamples)
        try container.encodeIfPresent(mixedAvgTps, forKey: .mixedAvgTps)
        try container.encodeIfPresent(mixedAvgLaneTps, forKey: .mixedAvgLaneTps)
        try container.encodeIfPresent(mixedSamples, forKey: .mixedSamples)
        try container.encodeIfPresent(mixedAvgPrefillTps, forKey: .mixedAvgPrefillTps)
        try container.encodeIfPresent(prefillAvgTps, forKey: .prefillAvgTps)
        try container.encodeIfPresent(prefillSamples, forKey: .prefillSamples)
        try container.encodeIfPresent(prefillSharePct, forKey: .prefillSharePct)
        try encodeSpeed(lastCleanAvgTps, .lastCleanAvgTps)
        try container.encodeIfPresent(lastCleanAt.map(UsageDate.format), forKey: .lastCleanAt)
        try container.encodeIfPresent(waitingPromptTokens, forKey: .waitingPromptTokens)
        try container.encode(running, forKey: .running)
        try container.encode(waiting, forKey: .waiting)
        try container.encodeIfPresent(reportedLanesTotal, forKey: .lanesTotal)
        try container.encodeIfPresent(reportedLanesOurs, forKey: .lanesOurs)
        try container.encodeIfPresent(checkedAt.map(UsageDate.format), forKey: .checkedAt)
        if usageStale { try container.encode(true, forKey: .usageStale) }
        try container.encodeIfPresent(speedKind?.rawValue, forKey: .speedKind)
        if carriedAllMixed { try container.encode(true, forKey: .carriedAllMixed) }
        if speedTimes != SpeedTimes() { try container.encode(speedTimes, forKey: .speedTimes) }
    }

    /// Takes over the speed times of a status that was dropped from the same endpoint.
    mutating func recall(_ times: SpeedTimes) { speedTimes.merge(times) }

    /// The number shown as Spark's speed, where it came from and when its newest sample was taken.
    struct Headline: Equatable {
        enum Source: Equatable {
            case cleanAverage, activeAverage, lastCleanAverage, lastAverage, plottedAverage, lastReading
        }

        let value: Double
        let source: Source
        let at: Date?
        /// Every sample behind an all-decode average is known to have run beside prefill.
        var allMixed = false

        /// A Ladder's last average, kept after its window emptied or Spark went offline.
        var isCarried: Bool { source == .lastCleanAverage || source == .lastAverage }

        var label: String {
            switch source {
            case .cleanAverage, .lastCleanAverage: return "Avg decoding"
            case .activeAverage, .lastAverage: return allMixed ? "Avg with prefill" : "All-decode avg"
            case .plottedAverage: return "Avg while running"
            case .lastReading: return "Last reading"
            }
        }
    }

    /// Average tok/s while actually decoding, never 0. A native Ladder is the authority: its clean average (decode
    /// with no prefill beside it), else its all-decode average, else the last of each in the same order, else
    /// nothing. Older Ladders and legacy health average nothing, so Dockside's own plotted samples stand in, then
    /// the last positive `tps` reading.
    func headline(plottedAverage: Double? = nil) -> Headline? {
        func positive(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        if hasActiveDecodeFields {
            if let samples = cleanSamples, samples > 0, let value = positive(cleanAvgTps) {
                return Headline(value: value, source: .cleanAverage, at: lastCleanAt)
            }
            if let value = positive(activeAvgTps) {
                let allMixed = (mixedSamples ?? 0) > 0 && mixedSamples == activeSamples
                return Headline(value: value, source: .activeAverage, at: lastActiveAt, allMixed: allMixed)
            }
            if let value = positive(lastCleanAvgTps) {
                return Headline(value: value, source: .lastCleanAverage, at: lastCleanAt)
            }
            return positive(lastActiveAvgTps).map {
                Headline(value: $0, source: .lastAverage, at: lastActiveAt, allMixed: carriedAllMixed)
            }
        }
        // The plotted average is as old as its newest accepted sample, not as whatever speed was read since.
        if let value = positive(plottedAverage) {
            return Headline(value: value, source: .plottedAverage, at: speedTimes.decoded ?? tpsAt)
        }
        return positive(tps).map { Headline(value: $0, source: .lastReading, at: tpsAt) }
    }

    /// The per-lane figure that belongs to the headline average. The contract sends none for a last clean average.
    var laneAverage: Double? {
        switch headline()?.source {
        case .cleanAverage: return cleanAvgLaneTps
        case .activeAverage: return activeAvgLaneTps
        case .lastAverage: return lastActiveAvgLaneTps
        default: return nil
        }
    }

    /// Whenever the headline is not being decoded right now (carried over, offline, idle, prefilling or unknown), the
    /// time to age it from.
    func ageDate(of headline: Headline, at now: Date) -> Date? {
        !headline.isCarried && isLiveDecoding(at: now) ? nil : headline.at
    }

    /// When the instantaneous values were read; nil for a reading that carries no time of its own.
    var readAt: Date? { (hasActiveDecodeFields ? decodeAt : tpsAt) ?? checkedAt }

    /// True while the reading is recent enough to speak for what Spark is doing right now. Every instantaneous phase,
    /// rate and inferred lane follows this one rule, and an undated reading has none of them.
    func isFresh(at now: Date) -> Bool {
        guard reachable, !isStale(at: now), let readAt else { return false }
        return Self.speedSampleAge.contains(now.timeIntervalSince(readAt))
    }

    /// The prefill rate while prefill is running now.
    func livePrefill(at now: Date) -> Double? {
        guard isFresh(at: now), let prefill = prefillTps, prefill > 0 else { return nil }
        return prefill
    }

    /// The one compact line shown while prefill runs, with decode dashed when nothing is decoding.
    func prefillLine(at now: Date) -> String? {
        guard let prefill = livePrefill(at: now) else { return nil }
        let decode = decodeTps.flatMap { $0 > 0 ? Self.speedString($0) : nil } ?? "--"
        return "decode \(decode) tok/s · prefill \(Self.speedString(prefill)) tok/s"
    }

    /// The same two rates for a Dock cell, longest form first. Prefill runs in the hundreds, so it loses its decimal.
    func prefillForms(at now: Date) -> [String] {
        guard let prefill = livePrefill(at: now) else { return [] }
        let decode = decodeTps.flatMap { $0 > 0 ? Self.speedString($0) : nil } ?? "--"
        let pre = prefill >= 10 ? prefill.formatted(.number.precision(.fractionLength(0))) : Self.speedString(prefill)
        return ["decode \(decode) · prefill \(pre)", "dec \(decode) · pre \(pre)", "\(decode) · pre \(pre)"]
    }

    /// What prefill did to the window, as labelled figures for the zoom card, its tooltip and VoiceOver. Empty on a
    /// Ladder that does not split its averages, and offline.
    var prefillDetails: [(label: String, value: String)] {
        func rate(_ value: Double) -> String { "\(Self.speedString(value)) tok/s" }
        var rows: [(label: String, value: String)] = []
        let headline = headline()
        // An all-mixed window's headline already is the with-prefill figure.
        if let mixed = mixedAvgTps, !(headline?.source == .activeAverage && headline?.allMixed == true) {
            rows.append(("With prefill", rate(mixed)))
        }
        if let prefill = mixedAvgPrefillTps ?? prefillAvgTps { rows.append(("Prefill avg", rate(prefill))) }
        if let share = prefillSharePct { rows.append(("Prefill share", "\(share)%")) }
        // A queue from a reply that carries no time could be from any moment.
        if let tokens = waitingPromptTokens, readAt != nil {
            let text = tokens.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
            rows.append(("Waiting prompt", "\(text) tok"))
        }
        return rows
    }

    /// One decimal; a small positive speed below 0.1 reads "<0.1" rather than "0.0".
    static func speedString(_ value: Double) -> String {
        value > 0 && value < 0.1 ? "<0.1" : value.formatted(.number.precision(.fractionLength(1)))
    }

    /// Seconds with one decimal, or with significant digits when short enough for one decimal to lose them.
    private static func secondsString(_ seconds: Double) -> String {
        let number = FloatingPointFormatStyle<Double>.number.grouping(.never)
        return seconds.formatted(seconds < 10 ? number.precision(.significantDigits(1...3))
                                 : number.precision(.fractionLength(0...1)))
    }

    /// A duration for a tight caption: "1 hr", "90 min", "48 hr", "90.5 s", "0.04 s".
    static func windowShort(_ seconds: Double) -> String {
        if seconds >= 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 { return "\(Int(seconds / 3600)) hr" }
        if seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 { return "\(Int(seconds / 60)) min" }
        return "\(secondsString(seconds)) s"
    }

    /// The same duration as VoiceOver says it: "1 hour", "1 hour 30 minutes", "90.5 seconds".
    static func windowSpoken(_ seconds: Double) -> String {
        guard seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 else {
            return "\(secondsString(seconds)) seconds"
        }
        let minutes = Int(seconds / 60), hours = minutes / 60, rest = minutes % 60
        let hourText = hours == 0 ? nil : hours == 1 ? "1 hour" : "\(hours) hours"
        let minuteText = rest == 0 ? nil : rest == 1 ? "1 minute" : "\(rest) minutes"
        return [hourText, minuteText].compactMap { $0 }.joined(separator: " ")
    }

    /// The next moment an age written by `shortAge` or `longAge` from `date` reads differently.
    static func nextAgeChange(of date: Date, after now: Date) -> Date {
        let seconds = max(0, now.timeIntervalSince(date))
        let step: TimeInterval = seconds < 60 ? 1 : seconds < 3600 ? 60 : seconds < 129_600 ? 3600 : 86_400
        return date.addingTimeInterval(((seconds / step).rounded(.down) + 1) * step)
    }

    /// The same for text that counts minutes however long it has been: "Checked 125 min ago", "idle 125m".
    static func nextMinuteChange(of date: Date, after now: Date) -> Date {
        let seconds = max(0, now.timeIntervalSince(date))
        let step: TimeInterval = seconds < 60 ? 1 : 60
        return date.addingTimeInterval(((seconds / step).rounded(.down) + 1) * step)
    }

    static func shortAge(of date: Date, at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 129_600 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    static func longAge(of date: Date, at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds) s ago" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        if seconds < 129_600 { return "\(seconds / 3600) h ago" }
        return "\(seconds / 86_400) d ago"
    }

    private var phaseIsDecoding: Bool { phase == .decoding || phase == .mixed }

    /// True only while Spark is reachable, fresh, and actively decoding (never idle or prefill-only). A native
    /// Ladder says so through `phase`, never through the running count.
    func isLiveDecoding(at now: Date) -> Bool {
        guard reachable, !isStale(at: now) else { return false }
        if hasActiveDecodeFields { return phaseIsDecoding && isFresh(at: now) }
        // An older Ladder's speed needs a running lane and a time of its own that no idle reply has shown.
        guard running > 0, let tps, tps.isFinite, tps > 0, let tpsAt, tpsAt > speedTimes.idle ?? .distantPast
        else { return false }
        return isFresh(at: now)
    }

    /// Instantaneous live decoding tok/s across lanes, or nil when not actively decoding.
    func liveDecodeSpeed(at now: Date) -> Double? {
        guard isLiveDecoding(at: now), let speed = hasActiveDecodeFields ? decodeTps : tps, speed > 0 else { return nil }
        return speed
    }

    /// Instantaneous Spark phase when reachable and fresh; nil when offline, old or unknown.
    func effectivePhase(at now: Date) -> Phase? {
        guard reachable, !isStale(at: now) else { return nil }
        if hasActiveDecodeFields { return isFresh(at: now) ? phase : nil }
        if isLiveDecoding(at: now) { return .decoding }
        return running == 0 && readAt != nil ? .idle : nil
    }

    /// False for a reply that carries no usable time: its counts could be from any moment and would never expire.
    private func isDated(at now: Date) -> Bool { checkedAt != nil || isFresh(at: now) }

    /// Whether the running and waiting counts describe Spark now. Without that, they read as dashes.
    func countsKnown(at now: Date) -> Bool { reachable && isDated(at: now) }

    /// Lanes to show as busy: a Spark decoding now occupies at least one even if the running count says none.
    func busyLanes(at now: Date) -> Int {
        guard isDated(at: now) else { return 0 }
        return hasActiveDecodeFields && isLiveDecoding(at: now) ? max(1, running) : running
    }

    /// Ladder's idle rule: no running lane, and either phase `idle` or, with no phase, no live speed.
    private var reportsIdle: Bool {
        guard running == 0 else { return false }
        guard hasActiveDecodeFields else { return true }
        if let phase { return phase == .idle }
        return (decodeTps ?? 0) <= 0 && (prefillTps ?? 0) <= 0
    }

    /// Which kind of speed a reading measures: a native Ladder's decode rate, or the plain `tps` of an older Ladder or
    /// of legacy Spark health. Nil when this reading cannot tell.
    enum Measurement: String { case native, legacy }

    /// A live native rate or a native average: a Ladder between live readings still holds its averages, while legacy
    /// health sends them all as null.
    private var hasNativeSpeed: Bool {
        decodeTps != nil || prefillTps != nil || phase != nil
            || [activeAvgTps, lastActiveAvgTps, cleanAvgTps, lastCleanAvgTps, mixedAvgTps, prefillAvgTps]
                .contains { $0 != nil }
    }

    /// The kind this reply's own fields describe, however old it is.
    private var declaredMeasurement: Measurement { hasNativeSpeed ? .native : .legacy }

    func measurement(at now: Date) -> Measurement? {
        reachable && !isStale(at: now) ? declaredMeasurement : nil
    }

    var speedText: String? { headline().map { Self.speedString($0.value) } }

    /// The model's name without its brand prefix and build suffix, for tight rows.
    var shortModel: String? {
        guard let model = models.first else { return nil }
        let parts = model.split(separator: "-").map(String.init)
        return parts.count > 2 ? parts[1..<3].joined(separator: " ") : model
    }

    func stateText(at now: Date) -> String {
        guard reachable else { return usageStale ? "stale" : "offline" }
        if lanesTotal == 0 { return "no lanes" }
        guard isDated(at: now) else { return "-- of \(lanesTotal) busy" }
        let busy = busyLanes(at: now)
        if busy > 0 || (hasActiveDecodeFields && !reportsIdle) { return "\(busy) of \(lanesTotal) busy" }
        guard let idleSince, now.timeIntervalSince(idleSince) >= 60 else { return "idle" }
        return "idle \(Int(now.timeIntervalSince(idleSince) / 60))m"
    }

    /// What to call a reading that shows nothing live: "stale" when it is Dockside's information that is old,
    /// "offline" only when the last reply said Spark was unreachable.
    func downWord(at now: Date) -> String {
        usageStale || (reachable && isStale(at: now)) ? "stale" : "offline"
    }

    /// Short status text for tight bubble rows: the phase word on the native contract, with the average's age when
    /// it is old news, and `stateText(at:)` for older feeds or an unknown phase. `short` abbreviates long words.
    func bubbleStateText(at now: Date, short: Bool = false) -> String {
        guard reachable, !isStale(at: now) else {
            guard let at = headline()?.at else { return downWord(at: now) }
            return "\(downWord(at: now)) · \(Self.shortAge(of: at, at: now))"
        }
        if lanesTotal == 0 { return "no lanes" }
        guard hasActiveDecodeFields, let phase = effectivePhase(at: now) else {
            let state = stateText(at: now)
            guard hasActiveDecodeFields, let headline = headline(), let date = ageDate(of: headline, at: now) else {
                return state
            }
            // The average's age replaces the idle duration, so the row never carries two times.
            return "\(state.hasPrefix("idle") ? "idle" : state) · \(Self.shortAge(of: date, at: now))"
        }
        var word = phase.label
        if short {
            switch phase {
            case .decoding: word = "Decode"
            case .mixed: word = "Throttled"
            case .prefilling: word = "Prefill"
            case .idle: break
            }
        }
        if let headline = headline() {
            if let date = ageDate(of: headline, at: now) { return "\(word) · \(Self.shortAge(of: date, at: now))" }
        } else if phase == .idle, let idleSince, now.timeIntervalSince(idleSince) >= 60 {
            return "\(word) · \(Int(now.timeIntervalSince(idleSince) / 60))m"
        }
        return word
    }

    /// The status a poll result leaves on screen. A reading whose own `checkedAt` has gone stale stops
    /// showing live activity, and a partial offline reading keeps the models, lanes and last active average known.
    static func updated(after next: SparkStatus?, previous: SparkStatus?, at now: Date = Date()) -> SparkStatus? {
        // Nothing carries over from another endpoint.
        let previous = next != nil && previous?.source != next?.source ? nil : previous
        var next = next
        if let previous { next?.speedTimes.merge(previous.speedTimes) }
        // Read from the reply's own time, before any speed is carried into it.
        // A time from the far future is no reading of anything, and would block every speed until it passed.
        if let reply = next, reply.reachable, !reply.hasActiveDecodeFields, reply.running == 0, let at = reply.tpsAt,
           now.timeIntervalSince(at) >= Self.speedSampleAge.lowerBound {
            next?.speedTimes.merge(SpeedTimes(idle: at))
        }
        if var next, next.reachable, !next.isStale(at: now) {
            next.idleSince = next.reportsIdle ? previous?.idleSince ?? next.checkedAt ?? now : nil
            let kind = next.declaredMeasurement
            let sameKind = previous?.speedKind == nil || previous?.speedKind == kind
            next.speedKind = kind
            // An idle reply that leaves the speed out keeps the last one on screen, never one measured another way.
            // A current Ladder's null is its answer.
            if next.running == 0, next.tps == nil, sameKind,
               !(next.hasActiveDecodeFields && next.declared.contains(.tps)) {
                next.tps = previous?.tps
                next.tpsAt = previous?.tpsAt
            }
            if !next.hasActiveDecodeFields, next.isLiveDecoding(at: now) {
                next.speedTimes.merge(SpeedTimes(decoded: next.tpsAt))
            }
            return next
        }
        // Ladder can provide its cached reading even before this Dockside process sees a live response.
        if var next, !next.models.isEmpty || next.tps != nil || next.hasActiveDecodeFields
            || next.running > 0 || next.waiting > 0
            || next.reportedLanesTotal != nil || next.reportedLanesOurs != nil {
            next.idleSince = next.running == 0 ? previous?.idleSince : nil
            var status = next.offline(keeping: previous)
            status.usageStale = next.usageStale || next.isStale(at: now)
            return status
        }
        // No usable reply: a failed fetch leaves Dockside stale; a bare unreachable reply is Spark offline.
        var status = previous?.offline(keeping: nil)
        status?.usageStale = next.map { $0.isStale(at: now) } ?? true
        return status
    }

    /// What is on screen at `now`: a reachable status whose reading went stale counts as offline.
    func normalized(at now: Date) -> SparkStatus {
        guard reachable, isStale(at: now) else { return self }
        var status = offline(keeping: nil)
        status.usageStale = true
        return status
    }

    /// The moment this reading stops counting as live, when it carries a check time.
    var staleAt: Date? { checkedAt.map { $0.addingTimeInterval(Self.staleAfter) } }

    func isStale(at now: Date) -> Bool {
        checkedAt.map { now.timeIntervalSince($0) > Self.staleAfter } ?? false
    }

    /// Ladder's own average that is on show, with its per-lane figure.
    private var shownAverage: (headline: Headline, lane: Double?)? {
        guard hasActiveDecodeFields, let headline = headline() else { return nil }
        return (headline, laneAverage)
    }

    /// The speeds of `known` that may stand in for what this reply left out: none it answered itself, even with a
    /// current Ladder's null, and none measured another way.
    private func fillableSpeeds(from known: SparkStatus) -> SparkStatus {
        var earlier = known
        let otherKind = hasNativeSpeed && known.speedKind == .legacy
        if otherKind || declared.contains(.lastCleanAvgTps) {
            (earlier.cleanAvgTps, earlier.lastCleanAvgTps, earlier.lastCleanAt) = (nil, nil, nil)
        }
        if otherKind || declared.contains(.lastActiveAvgTps) {
            (earlier.activeAvgTps, earlier.lastActiveAvgTps, earlier.lastActiveAt) = (nil, nil, nil)
        }
        if otherKind || (hasActiveDecodeFields && declared.contains(.tps)) { (earlier.tps, earlier.tpsAt) = (nil, nil) }
        return earlier
    }

    /// This status as offline: no live activity, models, lanes and last average filled in from `known` where missing.
    private func offline(keeping known: SparkStatus?) -> SparkStatus {
        let earlier = known.map(fillableSpeeds)
        // Chosen before the window's figures are cleared, so going offline never swaps the number on screen. An
        // empty window already shows the last clean average first.
        let shown = shownAverage ?? earlier?.shownAverage
        var status = self
        status.reachable = false
        status.running = 0
        status.waiting = 0
        status.decodeTps = nil
        status.prefillTps = nil
        status.phase = nil
        status.laneTps = nil
        // Offline, any average is a last one: keep it, with its time, to be shown dimmed with its age. The window's
        // prefill figures describe a window that is gone, so they are dropped.
        if status.lastCleanAvgTps == nil { status.lastCleanAvgTps = cleanAvgTps }
        if status.lastCleanAvgTps == nil, let earlier {
            status.lastCleanAvgTps = earlier.cleanAvgTps ?? earlier.lastCleanAvgTps
            status.lastCleanAt = earlier.lastCleanAt
        }
        status.cleanAvgTps = nil
        status.cleanAvgLaneTps = nil
        status.cleanSamples = nil
        status.mixedAvgTps = nil
        status.mixedAvgLaneTps = nil
        status.mixedSamples = nil
        status.mixedAvgPrefillTps = nil
        status.prefillAvgTps = nil
        status.prefillSamples = nil
        status.prefillSharePct = nil
        status.waitingPromptTokens = nil
        if status.lastActiveAvgTps == nil {
            status.lastActiveAvgTps = activeAvgTps
            status.lastActiveAvgLaneTps = activeAvgLaneTps
        }
        if status.lastActiveAvgTps == nil, let earlier {
            status.lastActiveAvgTps = earlier.activeAvgTps ?? earlier.lastActiveAvgTps
            status.lastActiveAvgLaneTps = earlier.activeAvgLaneTps ?? earlier.lastActiveAvgLaneTps
            status.lastActiveAt = earlier.lastActiveAt
        }
        status.activeAvgTps = nil
        status.activeAvgLaneTps = nil
        status.activeSamples = nil
        switch shown?.headline.source {
        case .activeAverage, .lastAverage:
            // The same average stays verified when an unreachable reply repeats it without the window's counts.
            status.carriedAllMixed = shown?.headline.allMixed == true || earlier?.shownAverage.map {
                $0.headline.allMixed && $0.headline.value == shown?.headline.value && $0.headline.at == shown?.headline.at
            } == true
            status.lastCleanAvgTps = nil
            status.lastCleanAt = nil
            status.lastActiveAvgTps = shown?.headline.value
            status.lastActiveAvgLaneTps = shown?.lane
            status.lastActiveAt = shown?.headline.at
        case .cleanAverage, .lastCleanAverage:
            status.lastCleanAvgTps = shown?.headline.value
            status.lastCleanAt = shown?.headline.at
        default:
            break
        }
        status.hasActiveDecodeFields = hasActiveDecodeFields || known?.hasActiveDecodeFields == true
        // A current Ladder's unreachable reply says nothing about how its speeds are measured.
        status.speedKind = hasNativeSpeed ? .native
            : known?.speedKind ?? speedKind ?? (hasActiveDecodeFields ? nil : .legacy)
        if status.models.isEmpty, let known { status.models = known.models }
        if status.tps == nil {
            status.tps = earlier?.tps
            status.tpsAt = earlier?.tpsAt
        }
        status.activeWindowSeconds = status.activeWindowSeconds ?? known?.activeWindowSeconds
        status.reportedLanesTotal = reportedLanesTotal ?? known?.reportedLanesTotal
        status.reportedLanesOurs = reportedLanesOurs ?? known?.reportedLanesOurs
        return status
    }
}

@MainActor
final class SparkPoller {
    private let defaults: UserDefaults
    private let session: URLSession?
    private let now: () -> Date
    private let onStatus: (SparkStatus?) -> Void
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var lastURL: URL?
    private var status: SparkStatus?
    /// The speed times of the status a stop dropped, so showing Spark again cannot accept a speed first seen idle.
    private var remembered: (url: URL, times: SparkStatus.SpeedTimes)?

    init(defaults: UserDefaults = .standard, session: URLSession? = nil, now: @escaping () -> Date = Date.init,
         onStatus: @escaping (SparkStatus?) -> Void) {
        self.defaults = defaults
        self.session = session
        self.now = now
        self.onStatus = onStatus
    }

    func start() {
        guard timer == nil, task == nil else { return }
        fetch()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        task?.cancel()
        task = nil
        if let lastURL, let status { remembered = (lastURL, status.speedTimes) }
        lastURL = nil
        status = nil
    }

    private func fetch() {
        let url = UsageClient.independentSparkURL(in: defaults)
        if lastURL != url {
            lastURL = url
            publish(nil)
        }
        guard let url else { schedule(); return }
        task = Task { [weak self, session] in
            var next = await UsageClient.fetchSpark(from: url, session: session)
            guard let self, !Task.isCancelled else { return }
            if let remembered, remembered.url == url { next?.recall(remembered.times) }
            task = nil
            guard UsageClient.independentSparkURL(in: defaults) == url else { fetch(); return }
            schedule()
            publish(SparkStatus.updated(after: next, previous: status, at: now()))
        }
    }

    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fetch() }
        }
    }

    private func publish(_ next: SparkStatus?) {
        guard status != next else { return }
        status = next
        onStatus(next)
    }
}

enum UsageClient {
    enum ReadResult {
        case readings([UsageReading])
        case unavailable
    }

    /// Optional usage feed, set with `defaults write com.dhrlabs.dockside UsageFeedURL <url>`.
    static func feedURL(in defaults: UserDefaults) -> URL? {
        validatedFeedURL(defaults.string(forKey: "UsageFeedURL"))
    }

    static func sparkURL(in defaults: UserDefaults) -> URL? {
        validatedFeedURL(defaults.string(forKey: "SparkStatusURL"))
    }

    static func independentSparkURL(in defaults: UserDefaults) -> URL? {
        let url = sparkURL(in: defaults)
        return url == feedURL(in: defaults) ? nil : url
    }

    static func validatedFeedURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static let feedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        // The usage contract's total deadline: a reply still trickling in after it counts as a failed fetch.
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config, delegate: FeedTransport(), delegateQueue: nil)
    }()

    private final class FeedTransport: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(UsageClient.validatedFeedURL(request.url?.absoluteString) == nil ? nil : request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(serverTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }

    /// Account key shared by the desktop cache and the main Claude feed account.
    static let claudeAccount = "claude"
    static let codexAccount = "codex"

    static func claudeOrganizationID(in defaults: UserDefaults) -> String? {
        guard let id = defaults.string(forKey: "ClaudeOrganizationID")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return id.lowercased()
    }

    static func fetchClaude(cache: ClaudeDesktopUsageCache) async -> ReadResult {
        let scan = await Task.detached(priority: .utility) {
            cache.read()
        }.value
        guard let cached = scan.reading else { return .unavailable }
        return .readings(claudeReadings(from: cached.response, observedAt: cached.savedAt))
    }

    static func claudeReadings(after result: ReadResult, previous: [UsageReading]) -> [UsageReading] {
        guard case .readings(let readings) = result,
              let observedAt = latestObservation(in: readings) else { return previous }
        if let previousObservedAt = latestObservation(in: previous), previousObservedAt > observedAt {
            return previous
        }
        return readings
    }

    fileprivate static func claudeReadings(from response: ClaudeResponse, observedAt: Date) -> [UsageReading] {
        // Accounts without a five-hour limit (Max) send no five_hour window; show no 5h meter for them.
        var readings: [UsageReading] = []
        if let fiveHour = response.fiveHour {
            readings.append(claudeReading(fiveHour, label: "Claude 5h",
                                          duration: 5 * 3600, observedAt: observedAt))
        }
        readings.append(claudeReading(response.sevenDay, label: "Claude",
                                      duration: 7 * 86400, observedAt: observedAt, isWeekly: true))
        if let fable = fableReading(from: response.limits, observedAt: observedAt) {
            readings.append(fable)
        } else if let window = response.fable, let reset = UsageDate.parse(window.resetsAt) {
            readings.append(UsageReading(label: "Claude Fable", provider: .claude, duration: 7 * 86400,
                                         used: window.utilization, resetsAt: reset, observedAt: observedAt,
                                         stateIsOK: true, hoverOnly: true, account: claudeAccount))
        }
        return readings
    }

    /// The weekly limit scoped to Fable, when the payload carries one with a number and a date.
    static func fableReading(from limits: [ClaudeLimit]?, observedAt: Date) -> UsageReading? {
        guard let limit = (limits ?? []).first(where: {
            $0.kind == "weekly_scoped" && $0.scope?.model?.displayName == "Fable"
        }), let percent = limit.percent, (0...100).contains(percent),
              let resetsAt = UsageDate.parse(limit.resetsAt) else { return nil }
        return UsageReading(label: "Claude Fable", provider: .claude, duration: 7 * 86400,
                            used: percent, resetsAt: resetsAt, observedAt: observedAt,
                            stateIsOK: true, hoverOnly: true, account: claudeAccount)
    }

    fileprivate static func fetchFeed(from url: URL) async -> UsageFeed? {
        await fetchJSON(from: url, session: feedSession)
    }

    static func fetchSpark(from url: URL, session: URLSession? = nil) async -> SparkStatus? {
        struct Envelope: Decodable { let spark: SparkStatus? }
        let response: Envelope? = await fetchJSON(from: url, session: session ?? feedSession)
        var spark = response?.spark
        spark?.source = url.absoluteString
        return spark
    }

    /// The most a feed or Spark response may carry before it is dropped.
    static let maxResponseBytes = 1024 * 1024

    private static func fetchJSON<Response: Decodable>(from url: URL, session: URLSession) async -> Response? {
        guard let (bytes, response) = try? await session.bytes(from: url),
              let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.expectedContentLength <= Int64(maxResponseBytes) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxResponseBytes { return nil }
            }
        } catch {
            return nil
        }
        return try? JSONDecoder().decode(Response.self, from: data)
    }

    /// Feed accounts to show, in order, from `defaults write com.dhrlabs.dockside UsageFeedAccounts "Codex,Work"`.
    static func feedAccountNames(in defaults: UserDefaults) -> [String] {
        accountNames(from: defaults.string(forKey: "UsageFeedAccounts"))
    }

    static func accountNames(from text: String?) -> [String] {
        var names: [String] = []
        for entry in (text ?? "").split(separator: ",") {
            let name = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                names.append(name)
            }
        }
        return names.isEmpty ? ["Codex"] : names
    }

    static func feedReadings(from accounts: [FeedAccount], names: [String]) -> [UsageReading] {
        feedReadings(after: accounts, previous: [], names: names)
    }

    static func feedReadings(after accounts: [FeedAccount]?, previous: [UsageReading], names: [String],
                             now: Date = Date()) -> [UsageReading] {
        let geminiListed = names.contains { $0.caseInsensitiveCompare("Gemini") == .orderedSame }
        return names.flatMap { name -> [UsageReading] in
            let prior = configuredFeedReadings(previous, names: [name])
            let alias = !geminiListed && name.lowercased() == "antigravity" ? "Gemini" : nil
            let fresh = readings(from: accounts ?? [], name: name, alias: alias, now: now)
            return preferCachedFeedReadings(prior, over: fresh, at: now) ? prior : fresh
        }
    }

    static func lastGoodAccounts(after accounts: [FeedAccount], previous: [FeedAccount]) -> [FeedAccount] {
        let now = Date()
        var merged = accounts
        for cached in previous {
            guard let name = cached.name else { continue }
            let prior = readings(from: [cached], name: name, now: now)
            let fresh = readings(from: accounts, name: name, now: now)
            guard preferCachedFeedReadings(prior, over: fresh, at: now) else { continue }
            if let index = merged.firstIndex(where: { $0.name?.caseInsensitiveCompare(name) == .orderedSame }) {
                merged[index] = cached
            } else {
                merged.append(cached)
            }
        }
        return merged
    }

    private static func preferCachedFeedReadings(_ prior: [UsageReading], over fresh: [UsageReading], at now: Date) -> Bool {
        guard prior.contains(where: { !$0.hoverOnly && $0.isCurrent(at: now) }) else { return false }
        guard fresh.contains(where: { !$0.hoverOnly && $0.isCurrent(at: now) }) else { return true }
        guard let priorAt = latestObservation(in: prior), let freshAt = latestObservation(in: fresh) else { return false }
        return priorAt > freshAt
    }

    static func configuredFeedReadings(_ readings: [UsageReading], names: some Collection<String>) -> [UsageReading] {
        names.flatMap { name in
            let accountID = feedAccountID(for: name)
            return readings.filter { $0.account?.caseInsensitiveCompare(accountID) == .orderedSame }
        }
    }

    /// Local readings fill only the accounts the feed does not list; a listed account shows the feed alone.
    static func mergedReadings(localClaude: [UsageReading], localCodex: [UsageReading] = [],
                               feed: [UsageReading], feedURL: URL?,
                               feedAccountNames: [String], now: Date = Date()) -> [UsageReading] {
        let currentLocalCodex = localCodex.filter { !$0.hoverOnly && $0.isCurrent(at: now) }
        guard feedURL != nil else { return localClaude + currentLocalCodex }
        let accounts = feedAccountNames.map { $0.lowercased() }
        let includesClaude = accounts.contains(claudeAccount)
        let localAfterClaude = accounts.contains(codexAccount) ? [] : currentLocalCodex
        let first = includesClaude ? [] : localClaude + localAfterClaude
        return first + feedAccountNames.flatMap { name -> [UsageReading] in
            let rows = configuredFeedReadings(feed, names: [name])
            switch name.lowercased() {
            case claudeAccount: return rows + localAfterClaude
            case let key where dormantUntilCurrent.contains(key): return rows.filter { $0.isCurrent(at: now) }
            default: return rows
            }
        }
    }

    /// Lean providers stay hidden until the feed carries a current reading for them.
    static let dormantUntilCurrent: Set<String> = ["grok", "deepseek", "openrouter"]

    private static func latestObservation(in readings: [UsageReading]) -> Date? {
        readings.compactMap { $0.stateIsOK ? $0.observedAt : nil }.max()
    }

    static func feedCoversAntigravity(url: URL?, names: [String]) -> Bool {
        url != nil && names.contains { ["gemini", "antigravity"].contains($0.lowercased()) }
    }

    static func feedCoversClaude(url: URL?, names: [String]) -> Bool {
        url != nil && names.contains { $0.lowercased() == claudeAccount }
    }

    static func feedCoversCodex(url: URL?, names: [String]) -> Bool {
        url != nil && names.contains { $0.lowercased() == codexAccount }
    }

    static func codexReadings(after result: ReadResult, previous: [UsageReading],
                              now: Date = Date()) -> [UsageReading] {
        if case .readings(let readings) = result {
            let current = readings.filter { $0.isCurrent(at: now) }
            if !current.isEmpty { return current }
        }
        return previous.filter { $0.isCurrent(at: now) }
    }

    static func fetchCodex(at path: String? = nil, timeout: Duration = .seconds(15)) async -> ReadResult {
        guard !Task.isCancelled else { return .unavailable }
        let run = OSAllocatedUnfairLock(initialState: Subprocess.Run())
        let result = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { () -> ReadResult in
                guard let path = path ?? codexPath(),
                      let output = await codexOutput(at: path, run: run, timeout: timeout) else { return .unavailable }
                return parseCodex(output, now: Date())
            }.value
        } onCancel: {
            run.withLock { state in
                state.cancelled = true
                state.terminate(using: SIGTERM)
            }
        }
        return Task.isCancelled ? .unavailable : result
    }

    static func codexPath() -> String? { usageCLIPath(named: "codex") }

    // App-server keeps stdout open after answering. Read only through the rate-limit reply.
    static func codexOutput(at path: String, run: OSAllocatedUnfairLock<Subprocess.Run>,
                            timeout: Duration = .seconds(15)) async -> Data? {
        guard let output = Subprocess.makePipe() else { return nil }
        guard let input = Subprocess.makePipe(nonblockingRead: false) else {
            close(output.read)
            close(output.write)
            return nil
        }
        let deadline = SuspendingClock.now + timeout
        // The npm launcher uses /usr/bin/env to find Node, even when Dockside starts outside a shell.
        let inheritedPath = getenv("PATH").map { String(cString: $0) } ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let searchPath = ([inheritedPath] + usageCLIDirectories).joined(separator: ":")
        let launched = fcntl(input.write, F_SETNOSIGPIPE, 1) != -1
            && fcntl(input.write, F_SETFL, O_NONBLOCK) != -1
            && Subprocess.spawn(at: path, arguments: ["app-server"], input: input, output: output,
                             searchPath: searchPath, run: run)
        close(input.read)
        close(output.write)

        func collect() async -> Data? {
            let requests = """
                {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"dockside","version":"0.1.0"}}}
                {"jsonrpc":"2.0","method":"initialized"}
                {"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}

                """
            // The full handshake fits in one atomic pipe write.
            let bytes = Data(requests.utf8)
            let written = bytes.withUnsafeBytes { buffer in
                var count: Int
                repeat { count = Darwin.write(input.write, buffer.baseAddress, buffer.count) } while count == -1 && errno == EINTR
                return count
            }
            guard written == bytes.count else { return nil }

            let decoder = JSONDecoder()
            var pending = Data()
            var received = 0
            var buffer = [UInt8](repeating: 0, count: 8192)
            let limit = 1024 * 1024
            while received < limit && !Task.isCancelled && !run.withLock({ $0.cancelled }) && SuspendingClock.now < deadline {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(output.read, $0.baseAddress, min($0.count, limit - received))
                }
                if count > 0 {
                    received += count
                    // The bytes held from the previous read have already been searched for line endings.
                    var searchStart = pending.endIndex
                    pending.append(contentsOf: buffer.prefix(count))
                    while let newline = pending[searchStart...].firstIndex(of: 0x0A) {
                        let line = pending.prefix(upTo: newline)
                        if (try? decoder.decode(CodexReply.ID.self, from: line))?.id == 2 { return line }
                        pending.removeSubrange(pending.startIndex...newline)
                        searchStart = pending.startIndex
                    }
                } else if count == 0 {
                    return (try? decoder.decode(CodexReply.ID.self, from: pending))?.id == 2 ? pending : nil
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN {
                    try? await Task.sleep(for: .milliseconds(20))
                } else {
                    return nil
                }
            }
            return nil
        }

        let reply = launched ? await collect() : nil
        close(input.write)
        close(output.read)
        if launched { await terminateAndReap(run, using: SIGTERM) }
        return reply
    }

    static func parseCodex(_ output: Data, now: Date) -> ReadResult {
        guard let reply = try? JSONDecoder().decode(CodexReply.self, from: output), reply.id == 2,
              let result = reply.result else { return .unavailable }
        let resets = codexBankedResets(in: output, now: now)
        var slots: [Bool: UsageReading] = [:]
        for window in [result.rateLimits.primary?.value, result.rateLimits.secondary?.value].compactMap({ $0 }) {
            let isWeekly: Bool
            switch window.windowDurationMins {
            case 300: isWeekly = false
            case 10080: isWeekly = true
            default: continue
            }
            guard window.usedPercent.isFinite, (0...100).contains(window.usedPercent),
                  window.resetsAt.isFinite, window.resetsAt > 0 else { continue }
            let reading = UsageReading(label: isWeekly ? "Codex" : "Codex 5h", provider: .codex,
                                       duration: isWeekly ? 7 * 86400 : 5 * 3600, used: window.usedPercent,
                                       resetsAt: Date(timeIntervalSince1970: window.resetsAt), observedAt: now,
                                       stateIsOK: true, account: codexAccount, isWeekly: isWeekly, bankedResets: resets)
            guard reading.isCurrent(at: now) else { continue }
            if slots[isWeekly] == nil { slots[isWeekly] = reading }
        }
        let readings = [slots[false], slots[true]].compactMap { $0 }
        return readings.isEmpty ? .unavailable : .readings(readings)
    }

    private static func codexBankedResets(in output: Data, now: Date) -> [BankedReset]? {
        guard let reply = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
              let result = reply["result"] as? [String: Any],
              let resetCredits = result["rateLimitResetCredits"] as? [String: Any],
              let number = resetCredits["availableCount"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), !["d", "f"].contains(String(cString: number.objCType)),
              let count = Int(number.stringValue), count >= 0 else { return nil }
        guard let credits = resetCredits["credits"] as? [Any] else { return nil }
        let available = credits.compactMap { value -> BankedReset? in
            guard let credit = value as? [String: Any], credit["status"] as? String == "available",
                  let expiry = credit["expiresAt"] as? NSNumber, CFGetTypeID(expiry) != CFBooleanGetTypeID(),
                  expiry.doubleValue.isFinite, expiry.doubleValue > now.timeIntervalSince1970,
                  let title = credit["title"] as? String,
                  let kind = title == "Full reset" ? "full" : credit["resetType"] as? String else { return nil }
            return BankedReset(kind: kind, title: title, expiresAt: Date(timeIntervalSince1970: expiry.doubleValue))
        }
        guard available.count == count else { return nil }
        return available.sorted { $0.expiresAt < $1.expiresAt }
    }

    /// A failed read keeps the last readings; a successful read, even an empty one, replaces them.
    static func antigravityReadings(after result: ReadResult, previous: [UsageReading]) -> [UsageReading] {
        if case .readings(let readings) = result { return readings }
        return previous
    }

    static func fetchAntigravity(at path: String? = nil, timeout: Duration = .seconds(15),
                                 defaults: UserDefaults = .standard) async -> ReadResult {
        guard !feedCoversAntigravity(url: feedURL(in: defaults), names: feedAccountNames(in: defaults)),
              !Task.isCancelled else { return .unavailable }
        let run = OSAllocatedUnfairLock(initialState: Subprocess.Run())
        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { () -> ReadResult in
                guard !run.withLock({ $0.cancelled }), let path = path ?? antigravityPath(),
                      let output = await antigravityOutput(at: path, run: run, timeout: timeout) else { return .unavailable }
                return parseAntigravity(output, now: Date())
            }.value
        } onCancel: {
            // stop() can run during app termination, before the worker resumes.
            run.withLock { state in
                state.cancelled = true
                state.terminate(using: SIGKILL)
            }
        }
    }

    private static func antigravityPath() -> String? { usageCLIPath(named: "agy") }

    private static var usageCLIDirectories: [String] {
        [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
         "/opt/homebrew/bin", "/usr/local/bin"]
    }

    private static func usageCLIPath(named name: String) -> String? {
        let files = FileManager.default
        return usageCLIDirectories.lazy.map { "\($0)/\(name)" }.first { path in
            guard files.isExecutableFile(atPath: path) else { return false }
            let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            return (try? target.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }

    /// Runs `agy usage --json` without ever blocking a cooperative thread on the child, and reaps it before returning.
    static func antigravityOutput(at path: String, run: OSAllocatedUnfairLock<Subprocess.Run>,
                                  timeout: Duration = .seconds(15)) async -> Data? {
        guard let stdoutPipe = Subprocess.makePipe() else { return nil }
        defer { close(stdoutPipe.read) }
        // The suspending clock stops during Mac sleep, so a call in flight across sleep is not expired.
        let deadline = SuspendingClock.now + timeout
        let launched = Subprocess.spawn(at: path, arguments: ["usage", "--json"], output: stdoutPipe, run: run)
        close(stdoutPipe.write)
        guard launched else { return nil }

        func collect() async -> Data? {
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            var stdoutOpen = true
            while !Task.isCancelled && !run.withLock({ $0.cancelled }) && SuspendingClock.now < deadline {
                while stdoutOpen {
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(stdoutPipe.read, $0.baseAddress, $0.count) }
                    if count > 0 {
                        guard output.count + count <= 256 * 1024 else { return nil }
                        output.append(contentsOf: buffer.prefix(count))
                    } else if count == 0 {
                        stdoutOpen = false
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN {
                        break
                    } else {
                        return nil
                    }
                }
                // Keep the process group signalable while a helper holds stdout open.
                if !stdoutOpen {
                    let exitStatus = run.withLock { state in
                        state.reap()
                        return state.exitStatus
                    }
                    if let exitStatus { return exitStatus == 0 ? output : nil }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }

        let data = await collect()
        await terminateAndReap(run, using: SIGKILL)
        return data
    }

    /// Reap even after cancellation. Give a SIGTERM'd child a brief chance to exit before SIGKILL.
    private static func terminateAndReap(_ run: OSAllocatedUnfairLock<Subprocess.Run>, using signal: Int32) async {
        run.withLock { $0.terminate(using: signal) }
        if signal != SIGTERM, reaped(run) { return }
        await Task.detached(priority: .utility) {
            if signal == SIGTERM {
                // Keep the group leader's PID reserved through escalation even if it exits first.
                try? await Task.sleep(for: .milliseconds(100))
                run.withLock { $0.terminate(using: SIGKILL) }
            }
            for _ in 0..<100 {
                try? await Task.sleep(for: .milliseconds(10))
                if reaped(run) { return }
            }
            // A child stuck in the kernel is handed to a blocking wait; the run can no longer signal it.
            guard let pid = run.withLock({ state in defer { state.pid = nil }; return state.pid }) else { return }
            Subprocess.reapInBackground(pid)
        }.value
    }

    private static func reaped(_ run: OSAllocatedUnfairLock<Subprocess.Run>) -> Bool {
        run.withLock { state in
            state.reap()
            return state.pid == nil
        }
    }

    static func parseAntigravity(_ output: Data, now: Date) -> ReadResult {
        guard let usage = try? JSONDecoder().decode(AntigravityUsage.self, from: output),
              usage.status == "SUCCESS" else { return .unavailable }
        var sawInvalid = false
        let buckets = usage.command.data.groups.compactMap(\.value).flatMap { group -> [AntigravityUsage.Bucket] in
            let isGemini = group.name?.lowercased().contains("gemini") == true
            if isGemini && group.buckets.contains(where: { $0.value == nil }) { sawInvalid = true }
            return group.buckets.compactMap(\.value).filter { bucket in
                isGemini || bucket.id?.lowercased().contains("gemini") == true
            }
        }
        let windows: [(name: String, label: String, duration: TimeInterval, isWeekly: Bool)] = [
            ("5h", "Gemini 5h", 5 * 3600, false),
            ("weekly", "Gemini", 7 * 86400, true)
        ]
        var readings: [UsageReading] = []
        var sawWeeklyUnstarted = false
        for window in windows {
            for bucket in buckets where bucket.window == window.name {
                let remaining = bucket.remainingFraction
                guard remaining.isFinite, (0...1).contains(remaining),
                      let resetsAt = UsageDate.parse(bucket.resetTime) else {
                    sawInvalid = true
                    continue
                }
                guard resetsAt.timeIntervalSince1970 > 0 else {
                    // A full rolling window reports the epoch until it starts; any other epoch bucket is malformed.
                    if resetsAt.timeIntervalSince1970 == 0 && remaining == 1 {
                        if window.isWeekly { sawWeeklyUnstarted = true }
                    } else {
                        sawInvalid = true
                    }
                    continue
                }
                readings.append(UsageReading(label: window.label, provider: .gemini, duration: window.duration,
                                             used: (1 - remaining) * 100, resetsAt: resetsAt, observedAt: now,
                                             stateIsOK: true, account: "gemini", isWeekly: window.isWeekly))
                break
            }
        }
        // An unstarted weekly window with nothing malformed means a fresh reset: an empty result clears stale
        // readings. An unstarted 5h window alone says nothing about the weekly one.
        return readings.isEmpty && !(sawWeeklyUnstarted && !sawInvalid) ? .unavailable : .readings(readings)
    }

    private static func feedAccountID(for name: String) -> String {
        name.lowercased() == claudeAccount ? claudeAccount : "feed:\(name)"
    }

    private static func readings(from accounts: [FeedAccount], name: String, alias: String? = nil, now: Date) -> [UsageReading] {
        feedRows(from: accounts, name: name, alias: alias, now: now).map { $0.markedFromFeed() }
    }

    private static func feedRows(from accounts: [FeedAccount], name: String, alias: String? = nil, now: Date) -> [UsageReading] {
        let account = accounts.first { $0.name?.caseInsensitiveCompare(name) == .orderedSame }
            ?? alias.flatMap { alias in accounts.first { $0.name?.caseInsensitiveCompare(alias) == .orderedSame } }
        let provider: UsageReading.Provider
        let displayName: String
        switch name.lowercased() {
        case claudeAccount:
            provider = account?.color.map { .feed(colorHex: $0) } ?? .claude
            displayName = "Claude"
        case codexAccount:
            provider = .codex
            displayName = "Codex"
        case "gemini", "antigravity":
            provider = .gemini
            displayName = name
        case "grok":
            provider = .grok
            displayName = "Grok"
        case "deepseek":
            provider = .deepseek
            displayName = "DeepSeek"
        case "openrouter":
            provider = .openrouter
            displayName = "OpenRouter"
        default:
            provider = .feed(colorHex: account?.color)
            displayName = name
        }
        let accountID = feedAccountID(for: name)
        guard let account else {
            return [UsageReading.empty(displayName, provider: provider, account: accountID,
                                       isAnthropicFeedAccount: provider == .claude)]
        }
        let isAnthropic = name.lowercased() == claudeAccount
            || account.maker?.caseInsensitiveCompare("Anthropic") == .orderedSame
        let observedAt = UsageDate.parse(account.at)
        var rowsByOrder: [Int: UsageReading] = [:]
        for window in account.windows ?? [] {
            let order: Int
            switch window.label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "5 hours", "five_hour": order = 0
            case "week", "seven_day": order = 1
            case "fable", "seven_day_overage_included": order = 2
            case "primary", "secondary":
                switch window.durationMins {
                case 300: order = 0
                case 10080: order = 1
                default: continue
                }
            default: continue
            }
            let label: String
            switch order {
            case 0: label = "\(displayName) 5h"
            case 2: label = "\(displayName) Fable"
            default: label = displayName
            }
            let row = UsageReading(label: label, provider: provider,
                                   duration: order == 0 ? 5 * 3600 : 7 * 86400, used: window.used,
                                   resetsAt: UsageDate.parse(window.resetsAt),
                                   observedAt: UsageDate.parse(window.measuredAt) ?? observedAt,
                                   stateIsOK: account.state == "ok", hoverOnly: order == 2,
                                   account: accountID, isWeekly: order == 1, bankedResets: account.resets,
                                   isAnthropicFeedAccount: isAnthropic, series: UsageSamplePoint.points(window.series),
                                   telemetry: account.telemetry)
            if let prior = rowsByOrder[order], prior.isCurrent(at: now) || !row.isCurrent(at: now) { continue }
            rowsByOrder[order] = row
        }
        let rows = rowsByOrder.sorted { $0.key < $1.key }.map(\.value)
        // A Fable window never takes the place of a reading the account would show
        // without it: with no five-hour and no weekly window the account keeps its
        // one empty meter, and the Fable row follows it in the hover card only.
        guard rows.contains(where: { !$0.hoverOnly }) else {
            return [UsageReading.empty(displayName, provider: provider, account: accountID, bankedResets: account.resets,
                                       isAnthropicFeedAccount: isAnthropic, telemetry: account.telemetry)] + rows
        }
        return rows
    }

    private static func claudeReading(
        _ window: ClaudeWindow?, label: String, duration: TimeInterval, observedAt: Date,
        isWeekly: Bool = false
    ) -> UsageReading {
        guard let window else { return .empty(label, provider: .claude, duration: duration, account: claudeAccount) }
        return UsageReading(label: label, provider: .claude, duration: duration,
                            used: window.utilization, resetsAt: UsageDate.parse(window.resetsAt),
                            observedAt: observedAt, stateIsOK: true,
                            account: claudeAccount, isWeekly: isWeekly)
    }

}

enum UsageDate {
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        return (try? fractional.parse(value)) ?? (try? plain.parse(value))
    }

    static func format(_ value: Date) -> String { fractional.format(value) }
}

private struct CodexReply: Decodable {
    let id: Int
    let result: Result?

    private enum CodingKeys: String, CodingKey { case id, result, error, method }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        let hasError = container.contains(.error) && (try? container.decodeNil(forKey: .error)) == false
        result = hasError ? nil : try container.decode(Result.self, forKey: .result)
    }

    struct ID: Decodable {
        let id: Int

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard !container.contains(.method), container.contains(.result) || container.contains(.error) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: container,
                                                       debugDescription: "Expected a JSON-RPC response")
            }
            id = try container.decode(Int.self, forKey: .id)
        }
    }

    struct Result: Decodable {
        let rateLimits: Windows
    }

    struct Windows: Decodable {
        let primary: UsageElement<Window>?
        let secondary: UsageElement<Window>?
    }

    struct Window: Decodable {
        let usedPercent: Double
        let windowDurationMins: Int
        let resetsAt: Double
    }

}

private struct AntigravityUsage: Decodable {
    let status: String
    let command: Command

    struct Command: Decodable {
        let data: Payload
    }

    struct Payload: Decodable {
        let groups: [UsageElement<Group>]
    }

    struct Group: Decodable {
        let name: String?
        let buckets: [UsageElement<Bucket>]
    }

    struct Bucket: Decodable {
        let id: String?
        let window: String
        let remainingFraction: Double
        let resetTime: String

        private enum CodingKeys: String, CodingKey {
            case id, window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }
}

private struct UsageFeed: Decodable {
    let accounts: [FeedAccount]
    let spark: SparkStatus?

    private enum CodingKeys: String, CodingKey {
        case accounts, spark
        case claudePool = "claude_pool", generatedAt = "generated_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let pool = (try? container.decodeIfPresent([UsageElement<LadderSeat>].self, forKey: .claudePool))?
            .compactMap(\.value) ?? []
        let generatedAt = try? container.decodeIfPresent(String.self, forKey: .generatedAt)
        spark = try? container.decodeIfPresent(SparkStatus.self, forKey: .spark)
        let entries = try? container.decodeIfPresent([UsageElement<Account>].self, forKey: .accounts)
        guard entries != nil || spark != nil else {
            throw DecodingError.dataCorruptedError(forKey: .accounts, in: container,
                                                   debugDescription: "Expected usage accounts or Spark status")
        }
        let values = (entries ?? []).compactMap(\.value)
        let ladder = values.compactMap { entry -> LadderAccount? in
            if case .ladder(let account) = entry { account } else { nil }
        }
        // Pool seats lead, so an unpooled Claude row never takes a seat's name; a seat Ladder has not
        // reported yet stays as an empty Anthropic account that keeps its mark and color.
        let seats = pool.map { seat in
            ladder.first { $0.family == .claude && $0.key == seat.key }?
                .feedAccount(seat: seat, generatedAt: generatedAt) ?? seat.emptyAccount
        }
        let seatNames = Set(pool.map { $0.feedName.lowercased() })
        let rest = values.compactMap { entry -> FeedAccount? in
            switch entry {
            case .legacy(let account):
                return account.name == nil ? nil : account
            case .ladder(let account):
                if account.family == .claude {
                    if pool.contains(where: { $0.key == account.key }) { return nil }
                    if seatNames.contains((account.label ?? account.family.displayName).lowercased()) { return nil }
                }
                return account.feedAccount(seat: nil, generatedAt: generatedAt)
            }
        }
        accounts = seats + rest
    }

    private enum Account: Decodable {
        case legacy(FeedAccount)
        case ladder(LadderAccount)

        private enum CodingKeys: String, CodingKey { case family }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.family) {
                self = .ladder(try LadderAccount(from: decoder))
            } else {
                self = .legacy(try FeedAccount(from: decoder))
            }
        }
    }
}

private struct LadderSeat: Decodable {
    let key: String
    let id: String
    let name: String
    let displayName: String?
    let color: String?

    private enum CodingKeys: String, CodingKey {
        case key, id, name, color
        case displayName = "display_name"
    }

    var feedName: String { displayName ?? (id == "personal" ? "Claude" : name) }

    var emptyAccount: FeedAccount {
        FeedAccount(name: feedName, maker: "Anthropic", state: "no reading", at: nil, color: color,
                    windows: [], resets: nil)
    }
}

private struct LadderAccount: Decodable {
    let key: String
    let family: Family
    let label: String?
    let dormant: Bool?
    let source: String?
    /// True when the feed sent any non-null `source`, even one that is not a string.
    let hasSource: Bool
    let fiveHour: UsageElement<Window>?
    let sevenDay: UsageElement<Window>?
    let fable: UsageElement<Window>?
    let primary: UsageElement<Window>?
    let secondary: UsageElement<Window>?
    let resets: [UsageElement<BankedReset>]?
    /// Optional verdict, machine split and draw guard; decoded apart so it never affects the windows.
    let telemetry: AccountTelemetry?

    private enum CodingKeys: String, CodingKey {
        case key, family, label, dormant, source, fable, primary, secondary, resets
        case fiveHour = "five_hour", sevenDay = "seven_day"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        family = try container.decode(Family.self, forKey: .family)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        dormant = try container.decodeIfPresent(Bool.self, forKey: .dormant)
        source = try? container.decodeIfPresent(String.self, forKey: .source)
        hasSource = container.contains(.source) && (try? container.decodeNil(forKey: .source)) == false
        fiveHour = try container.decodeIfPresent(UsageElement<Window>.self, forKey: .fiveHour)
        sevenDay = try container.decodeIfPresent(UsageElement<Window>.self, forKey: .sevenDay)
        fable = try container.decodeIfPresent(UsageElement<Window>.self, forKey: .fable)
        primary = try container.decodeIfPresent(UsageElement<Window>.self, forKey: .primary)
        secondary = try container.decodeIfPresent(UsageElement<Window>.self, forKey: .secondary)
        resets = try container.decodeIfPresent([UsageElement<BankedReset>].self, forKey: .resets)
        telemetry = AccountTelemetry.read(from: decoder)
    }

    enum Family: String, Decodable {
        case claude, codex, gemini, grok, deepseek, openrouter, spark

        var displayName: String {
            switch self {
            case .deepseek: "DeepSeek"
            case .openrouter: "OpenRouter"
            default: rawValue.capitalized
            }
        }
    }

    struct Window: Decodable {
        let used: Double
        let resetsAt: String
        let measuredAt: String?
        let durationMins: Double?
        /// Optional measured points, each `[unixSeconds, usedPercent]`.
        let series: [[Double]]?

        private enum CodingKeys: String, CodingKey {
            case used, series
            case resetsAt = "resets_at", measuredAt = "measured_at", durationMins = "duration_mins"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            used = try container.decode(Double.self, forKey: .used)
            resetsAt = try container.decode(String.self, forKey: .resetsAt)
            measuredAt = try container.decodeIfPresent(String.self, forKey: .measuredAt)
            durationMins = try container.decodeIfPresent(Double.self, forKey: .durationMins)
            series = UsageSamplePoint.sanitized(
                (try? container.decodeIfPresent([UsageElement<[Double]>].self, forKey: .series))?.compactMap(\.value))
        }

        func feedWindow(label: String, minutes: Double) -> FeedWindow? {
            // Agent Ladder reports an exhausted window as a little over 100.
            guard used.isFinite, used >= 0, UsageDate.parse(resetsAt) != nil else { return nil }
            return FeedWindow(label: label, used: min(used, 100), resetsAt: resetsAt,
                              durationMins: durationMins ?? minutes, measuredAt: measuredAt, series: series)
        }
    }

    func feedAccount(seat: LadderSeat?, generatedAt: String?) -> FeedAccount? {
        guard family != .spark else { return nil }
        let isClaude = family == .claude
        let name = isClaude ? seat?.feedName ?? label ?? family.displayName : family.displayName
        let hasReading = isClaude || (dormant != true && hasSource)
        var windows: [FeedWindow] = []
        if hasReading {
            windows = [fiveHour?.value?.feedWindow(label: "5 hours", minutes: 300),
                       sevenDay?.value?.feedWindow(label: "week", minutes: 10080),
                       fable?.value?.feedWindow(label: "Fable", minutes: 10080)].compactMap { $0 }
            // A slot without a duration is the five-hour window (primary) or the weekly one (secondary).
            for (slot, defaultMinutes) in [(primary, 300.0), (secondary, 10080.0)] {
                guard let slot = slot?.value else { continue }
                switch slot.durationMins ?? defaultMinutes {
                case 300: if let window = slot.feedWindow(label: "5 hours", minutes: 300) { windows.append(window) }
                case 10080: if let window = slot.feedWindow(label: "week", minutes: 10080) { windows.append(window) }
                default: continue
                }
            }
        }
        return FeedAccount(name: name, maker: isClaude ? "Anthropic" : nil,
                           state: hasReading ? "ok" : "no reading", at: generatedAt,
                           color: isClaude ? seat?.color : nil, windows: windows,
                           resets: resets?.compactMap(\.value), telemetry: telemetry)
    }
}

private struct FeedCache {
    static let defaultURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Dockside", isDirectory: true)
        .appendingPathComponent("last-feed.json")

    struct Snapshot: Codable {
        let endpoint: Data
        let accounts: [FeedAccount]
        let spark: SparkStatus?
    }

    let file: URL

    func load(for url: URL) -> Snapshot? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: UsageClient.maxResponseBytes + 1),
              data.count <= UsageClient.maxResponseBytes,
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.endpoint == endpoint(for: url) else { return nil }
        return snapshot
    }

    func save(accounts: [FeedAccount], spark: SparkStatus?, for url: URL) -> Snapshot {
        let snapshot = Snapshot(endpoint: endpoint(for: url), accounts: accounts, spark: spark)
        if let data = try? JSONEncoder().encode(snapshot), data.count <= UsageClient.maxResponseBytes {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return snapshot
    }

    // Bind the snapshot to its source without saving the URL, account keys, or other identity fields.
    private func endpoint(for url: URL) -> Data {
        Data(SHA256.hash(data: Data(url.absoluteString.utf8)))
    }
}

private struct UsageElement<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

struct FeedAccount: Codable {
    let name: String?
    let maker: String?
    let state: String?
    let at: String?
    /// Optional "#RRGGBB" meter color for accounts other than Codex.
    /// A color that is not a string decodes as absent so one odd account
    /// never keeps the rest of the feed from decoding.
    let color: String?
    let windows: [FeedWindow]?
    let resets: [BankedReset]?
    /// Optional verdict, machine split and draw guard; kept with the cached feed.
    let telemetry: AccountTelemetry?

    private enum CodingKeys: String, CodingKey {
        case name, maker, state, at, color, windows, resets, telemetry
    }

    fileprivate init(name: String, maker: String?, state: String, at: String?, color: String?,
                     windows: [FeedWindow], resets: [BankedReset]?, telemetry: AccountTelemetry? = nil) {
        self.name = name
        self.maker = maker
        self.state = state
        self.at = at
        self.color = color
        self.windows = windows
        self.resets = resets
        self.telemetry = telemetry
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        telemetry = try? container.decodeIfPresent(AccountTelemetry.self, forKey: .telemetry)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        maker = try? container.decodeIfPresent(String.self, forKey: .maker)
        state = try container.decodeIfPresent(String.self, forKey: .state)
        at = try container.decodeIfPresent(String.self, forKey: .at)
        color = try? container.decodeIfPresent(String.self, forKey: .color)
        windows = (try? container.decodeIfPresent([UsageElement<FeedWindow>].self, forKey: .windows))?
            .compactMap(\.value)
        resets = (try? container.decodeIfPresent([UsageElement<BankedReset>].self, forKey: .resets))?
            .compactMap(\.value)
    }
}

struct FeedWindow: Codable {
    let label: String?
    let used: Double?
    let resetsAt: String?
    let durationMins: Double?
    let measuredAt: String?
    /// Optional measured points, each `[unixSeconds, usedPercent]`; absent in feeds that send none.
    let series: [[Double]]?

    private enum CodingKeys: String, CodingKey { case label, used, resetsAt, durationMins, measuredAt, series }

    fileprivate init(label: String, used: Double, resetsAt: String, durationMins: Double, measuredAt: String?,
                     series: [[Double]]? = nil) {
        self.label = label
        self.used = used
        self.resetsAt = resetsAt
        self.durationMins = durationMins
        self.measuredAt = measuredAt
        self.series = series
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        used = try container.decodeIfPresent(Double.self, forKey: .used)
        resetsAt = try container.decodeIfPresent(String.self, forKey: .resetsAt)
        let minutes = try? container.decode(Double.self, forKey: .durationMins)
        durationMins = minutes.flatMap { $0.isFinite ? $0 : nil }
        measuredAt = try? container.decodeIfPresent(String.self, forKey: .measuredAt)
        series = UsageSamplePoint.sanitized(
            (try? container.decodeIfPresent([UsageElement<[Double]>].self, forKey: .series))?.compactMap(\.value))
    }
}
