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
    private(set) var bankedResets: [BankedReset]?
    let isAnthropicFeedAccount: Bool
    /// Measured points of this window the feed supplied, oldest first; nil when the feed sent none.
    private(set) var series: [UsageSamplePoint]?
    /// Optional feed detail for the account (verdict, machines, draw guard); nil when the feed sent none.
    private(set) var telemetry: AccountTelemetry?
    /// True when the reading came from the usage feed rather than this Mac's own pollers.
    private(set) var isFromFeed = false
    /// True when the account reads the configured feed, whichever source won this window.
    private(set) var isFeedBound = false

    /// Saved history stays on the feed's series while the account reads the feed, so an automatic
    /// change of winning source keeps the trajectory.
    var usesFeedHistory: Bool { isFromFeed || isFeedBound }

    func markedFromFeed() -> UsageReading {
        var copy = self
        copy.isFromFeed = true
        return copy
    }

    /// Fills the series, banked resets and telemetry this reading lacks from a feed reading of the same window.
    func carryingMetadata(from feed: UsageReading) -> UsageReading {
        guard let resetsAt, let other = feed.resetsAt,
              abs(resetsAt.timeIntervalSince(other)) <= UsageHistory.resetJitter else { return self }
        var copy = self
        copy.series = series ?? feed.series
        copy.bankedResets = bankedResets ?? feed.bankedResets
        copy.telemetry = telemetry ?? feed.telemetry
        return copy
    }

    /// This window under `lead`'s account identity and account-wide details, keeping its own numbers and series.
    func adopting(_ lead: UsageReading, label: String) -> UsageReading {
        var copy = UsageReading(label: label, provider: lead.provider, duration: duration, used: used, resetsAt: resetsAt,
                                observedAt: observedAt, stateIsOK: stateIsOK, hoverOnly: hoverOnly, account: lead.account,
                                isWeekly: isWeekly, bankedResets: lead.bankedResets,
                                isAnthropicFeedAccount: lead.isAnthropicFeedAccount, series: series,
                                telemetry: lead.telemetry)
        copy.isFromFeed = isFromFeed
        copy.isFeedBound = isFeedBound
        return copy
    }

    /// This reading under the feed account's identity, so every source of the account groups as one.
    func boundToFeed(label: String, provider: Provider, account: String, isAnthropic: Bool) -> UsageReading {
        var copy = UsageReading(label: label, provider: provider, duration: duration, used: used, resetsAt: resetsAt,
                                observedAt: observedAt, stateIsOK: stateIsOK, hoverOnly: hoverOnly, account: account,
                                isWeekly: isWeekly, bankedResets: bankedResets, isAnthropicFeedAccount: isAnthropic,
                                series: series, telemetry: telemetry)
        copy.isFromFeed = isFromFeed
        copy.isFeedBound = true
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

/// Where one account's reading currently comes from and how fresh each enabled source is.
struct AccountSourceStatus: Equatable {
    /// The sources the user left on for this account, whether or not they can run right now.
    var enabledSources: Set<UsageSource> = []
    /// The source whose reading is on screen; nil when none of the enabled sources has a current reading.
    var activeSource: UsageSource?
    var activeObservedAt: Date?
    var perSourceObservedAt: [UsageSource: Date] = [:]
}

/// The live source picture the Settings window shows: one status per account key plus the feed's own state.
struct UsageSourceSnapshot: Equatable {
    var accounts: [String: AccountSourceStatus] = [:]
    var feedConnected = false
    var feedLastUpdatedAt: Date?
    var feedAccountCount = 0
}

@MainActor
final class UsagePoller {
    private let onReadings: ([UsageReading]) -> Void
    private let onSpark: (SparkStatus?) -> Void
    private let onSourceStatus: (UsageSourceSnapshot) -> Void
    private let defaults: UserDefaults
    private let feedCache: FeedCache
    private let codexPath: String?
    private let antigravityPath: String?
    private let t3Reader: T3ProviderLogReader
    private var settingsTimer: Timer?
    private var claudeTimer: Timer?
    private var feedTimer: Timer?
    private var codexTimer: Timer?
    private var antigravityTimer: Timer?
    private var t3Timer: Timer?
    private var claudeTask: Task<Void, Never>?
    private var feedTask: Task<Void, Never>?
    private var codexTask: Task<Void, Never>?
    private var antigravityTask: Task<Void, Never>?
    private var t3Task: Task<Void, Never>?
    private var armedIntervals: [UsageSource: TimeInterval] = [:]
    private var claudeCache: ClaudeDesktopUsageCache
    private var claudeReadings: [UsageReading]
    private var t3Readings = UsageClient.emptyClaude
    private var feedReadings: [UsageReading] = []
    private var feedLastUpdatedAt: Date?
    private var feedLastFetchSucceeded = false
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
    /// Saved history is bound to the feed and the Claude organization, so a change of either republishes equal readings.
    private var lastPublishedFeedURL: URL?
    private var lastPublishedClaudeOrgID: String?
    private var lastPublishedSources: UsageSourceSnapshot?
    private var settings: DocksideSettings { DocksideSettings(defaults: defaults) }

    init(defaults: UserDefaults = .standard,
         claudeCacheDirectory: URL = ClaudeDesktopUsageCache.defaultDirectory,
         t3LogDirectory: URL = T3ProviderLogReader.defaultDirectory,
         feedCacheURL: URL = FeedCache.defaultURL, codexPath: String? = nil, antigravityPath: String? = nil,
         onSpark: @escaping (SparkStatus?) -> Void = { _ in },
         onSourceStatus: @escaping (UsageSourceSnapshot) -> Void = { _ in },
         onReadings: @escaping ([UsageReading]) -> Void) {
        self.defaults = defaults
        self.onReadings = onReadings
        self.onSpark = onSpark
        self.onSourceStatus = onSourceStatus
        feedCache = FeedCache(file: feedCacheURL)
        self.codexPath = codexPath
        self.antigravityPath = antigravityPath
        t3Reader = T3ProviderLogReader(directory: t3LogDirectory)
        claudeCache = ClaudeDesktopUsageCache(directory: claudeCacheDirectory,
                                              organizationID: UsageClient.claudeOrganizationID(in: defaults))
        claudeReadings = UsageClient.emptyClaude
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
        synchronizePolling()
    }

    func stop() {
        settingsTimer?.invalidate()
        settingsTimer = nil
        Self.cancel(timer: &claudeTimer, task: &claudeTask)
        Self.cancel(timer: &feedTimer, task: &feedTask)
        Self.cancel(timer: &codexTimer, task: &codexTask)
        Self.cancel(timer: &antigravityTimer, task: &antigravityTask)
        Self.cancel(timer: &t3Timer, task: &t3Task)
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

    /// True when the account is shown and the user left this source on, and the source can run now.
    private func wants(_ source: UsageSource, _ account: String) -> Bool {
        settings.accountEnabled(account) && settings.activeSources(for: account).contains(source)
    }

    /// The feed is polled when a URL is set and an enabled account reads it, or Spark shares its URL.
    private var feedWanted: Bool {
        guard UsageClient.feedURL(in: defaults) != nil else { return false }
        if settings.enabled(.spark) && UsageClient.independentSparkURL(in: defaults) == nil { return true }
        return settings.accounts().contains { wants(.feed, $0.key) }
    }

    private func interval(for source: UsageSource) -> TimeInterval {
        let cadence = settings.pollingCadence
        switch source {
        case .feed, .claudeDesktopCache, .localT3Logs: return cadence.localFeedInterval
        case .localCodexCLI, .localAntigravityCLI: return cadence.cliInterval
        }
    }

    private func arm(_ source: UsageSource) -> Timer {
        let seconds = interval(for: source)
        armedIntervals[source] = seconds
        return Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                switch source {
                case .feed: self?.fetchFeed()
                case .claudeDesktopCache: self?.fetchClaude()
                case .localT3Logs: self?.fetchT3()
                case .localCodexCLI: self?.fetchCodex()
                case .localAntigravityCLI: self?.fetchAntigravity()
                }
            }
        }
    }

    /// A cadence change reschedules every waiting timer at the new interval.
    private func rearmChangedTimers() {
        func rearm(_ source: UsageSource, _ timer: inout Timer?) {
            guard let current = timer, current.isValid, armedIntervals[source] != interval(for: source) else { return }
            current.invalidate()
            timer = arm(source)
        }
        rearm(.feed, &feedTimer)
        rearm(.claudeDesktopCache, &claudeTimer)
        rearm(.localT3Logs, &t3Timer)
        rearm(.localCodexCLI, &codexTimer)
        rearm(.localAntigravityCLI, &antigravityTimer)
    }

    private func synchronizePolling() {
        synchronizeSources()
        let url = lastFeedURL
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
        if feedWanted {
            if feedTimer?.isValid != true { fetchFeed() }
        } else {
            Self.cancel(timer: &feedTimer, task: &feedTask)
        }

        if wants(.claudeDesktopCache, "claude") {
            if claudeTimer?.isValid != true { fetchClaude() }
        } else {
            Self.cancel(timer: &claudeTimer, task: &claudeTask)
        }
        if wants(.localT3Logs, "claude") {
            if t3Timer?.isValid != true { fetchT3() }
        } else {
            Self.cancel(timer: &t3Timer, task: &t3Task)
        }
        if wants(.localCodexCLI, "codex") {
            if codexTimer?.isValid != true { fetchCodex() }
        } else {
            Self.cancel(timer: &codexTimer, task: &codexTask)
        }
        if wants(.localAntigravityCLI, "gemini") {
            if antigravityTimer?.isValid != true { fetchAntigravity() }
        } else {
            Self.cancel(timer: &antigravityTimer, task: &antigravityTask)
        }
        rearmChangedTimers()
    }

    private func fetchClaude() {
        guard wants(.claudeDesktopCache, "claude"), claudeTask == nil else { return }
        let organizationID = UsageClient.claudeOrganizationID(in: defaults)
        if claudeCache.organizationID != organizationID { publish() }
        claudeTask = Task { [claudeCache] in
            let result = await UsageClient.fetchClaude(cache: claudeCache)
            guard !Task.isCancelled else { return }
            claudeTask = nil
            guard wants(.claudeDesktopCache, "claude") else { return }
            guard UsageClient.claudeOrganizationID(in: defaults) == organizationID else {
                fetchClaude()
                return
            }
            claudeReadings = UsageClient.claudeReadings(after: result, previous: claudeReadings)
            claudeTimer?.invalidate()
            claudeTimer = arm(.claudeDesktopCache)
            publish()
        }
    }

    private func fetchT3() {
        guard wants(.localT3Logs, "claude"), t3Task == nil else { return }
        t3Task = Task { [t3Reader] in
            let result = await UsageClient.fetchT3Logs(reader: t3Reader)
            guard !Task.isCancelled else { return }
            t3Task = nil
            guard wants(.localT3Logs, "claude") else { return }
            t3Readings = UsageClient.t3Readings(after: result, previous: t3Readings)
            t3Timer?.invalidate()
            t3Timer = arm(.localT3Logs)
            publish()
        }
    }

    private func fetchFeed() {
        guard feedTask == nil else { return }
        synchronizeSources()
        publish()
        guard let url = lastFeedURL, feedWanted else { return }
        feedTask = Task {
            let feed = await UsageClient.fetchFeed(from: url)
            guard !Task.isCancelled else { return }
            feedTask = nil
            guard UsageClient.feedURL(in: defaults) == url, lastFeedURL == url else {
                fetchFeed()
                return
            }
            feedLastFetchSucceeded = feed != nil
            if feed != nil { feedLastUpdatedAt = Date() }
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
            feedTimer = arm(.feed)
            publish()
        }
    }

    private func fetchCodex(at path: String? = nil) {
        guard wants(.localCodexCLI, "codex"), codexTask == nil else { return }
        codexTask = Task {
            let result = await UsageClient.fetchCodex(at: path ?? codexPath)
            guard !Task.isCancelled else { return }
            codexTask = nil
            guard wants(.localCodexCLI, "codex") else { return }
            codexReadings = UsageClient.codexReadings(after: result, previous: codexReadings)
            codexTimer?.invalidate()
            codexTimer = arm(.localCodexCLI)
            publish()
        }
    }

    private func fetchAntigravity(at path: String? = nil) {
        guard wants(.localAntigravityCLI, "gemini"), antigravityTask == nil else { return }
        antigravityTask = Task {
            let result = await UsageClient.fetchAntigravity(at: path ?? antigravityPath)
            guard !Task.isCancelled else { return }
            antigravityTask = nil
            guard wants(.localAntigravityCLI, "gemini") else { return }
            antigravityReadings = UsageClient.antigravityReadings(after: result, previous: antigravityReadings)
            antigravityTimer?.invalidate()
            antigravityTimer = arm(.localAntigravityCLI)
            publish()
        }
    }

    /// Applies feed URL, Claude organization and account-list changes to the held readings: a new URL restores
    /// its cached snapshot, a new organization drops the old one's readings, and local readings for sources the
    /// user turned off are dropped.
    private func synchronizeSources() {
        let feedURL = UsageClient.feedURL(in: defaults)
        let names = UsageClient.feedAccountNames(in: defaults)
        if lastFeedURL != feedURL {
            Self.cancel(timer: &feedTimer, task: &feedTask)
            lastFeedURL = feedURL
            feedLastUpdatedAt = nil
            feedLastFetchSucceeded = false
            lastFeedSnapshot = feedURL.flatMap { feedCache.load(for: $0) }
            feedReadings = UsageClient.feedReadings(from: lastFeedSnapshot?.accounts ?? [], names: names)
            var cached = lastFeedSnapshot?.spark
            cached?.source = feedURL?.absoluteString
            feedSpark = SparkStatus.updated(after: cached, previous: nil)
            if lastSparkURL == nil && UsageClient.independentSparkURL(in: defaults) == nil { publishSpark(feedSpark) }
        }
        let organizationID = UsageClient.claudeOrganizationID(in: defaults)
        if claudeCache.organizationID != organizationID {
            Self.cancel(timer: &claudeTimer, task: &claudeTask)
            claudeCache = ClaudeDesktopUsageCache(directory: claudeCache.directory, organizationID: organizationID)
            claudeReadings = UsageClient.emptyClaude
        }
        feedReadings = UsageClient.configuredFeedReadings(feedReadings, names: names)
        if !wants(.claudeDesktopCache, "claude") { claudeReadings = UsageClient.emptyClaude }
        if !wants(.localT3Logs, "claude") { t3Readings = UsageClient.emptyClaude }
        if !wants(.localCodexCLI, "codex") { codexReadings = [] }
        if !wants(.localAntigravityCLI, "gemini") { antigravityReadings = [] }
    }

    private func publish() {
        let feedURL = UsageClient.feedURL(in: defaults)
        let organizationID = UsageClient.claudeOrganizationID(in: defaults)
        // Readings held for an earlier feed or organization never publish under the new one.
        if lastFeedURL != feedURL || claudeCache.organizationID != organizationID { synchronizeSources() }
        let names = UsageClient.feedAccountNames(in: defaults)
        let settings = settings
        let merged = UsageClient.merge(localClaude: claudeReadings, localT3: t3Readings, localCodex: codexReadings,
                                       localGemini: antigravityReadings, feed: feedReadings, feedURL: feedURL,
                                       feedAccountNames: names,
                                       enabledSources: { settings.enabledSources(for: $0) })
        let snapshot = UsageSourceSnapshot(accounts: merged.statuses,
                                           feedConnected: feedURL != nil && feedLastFetchSucceeded,
                                           feedLastUpdatedAt: feedURL == nil ? nil : feedLastUpdatedAt,
                                           feedAccountCount: feedURL == nil ? 0 : names.count)
        if lastPublishedSources != snapshot {
            lastPublishedSources = snapshot
            onSourceStatus(snapshot)
        }
        let displayed = settings.displayedReadings(merged.readings)
        guard lastPublished != displayed || lastPublishedFeedURL != feedURL
            || lastPublishedClaudeOrgID != organizationID else { return }
        lastPublished = displayed
        lastPublishedFeedURL = feedURL
        lastPublishedClaudeOrgID = organizationID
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
    /// How Ladder measured its speeds. Nil is a Ladder that predates the field, read as native.
    enum SpeedSource: String { case native, counter, legacy }
    private(set) var speedSource: SpeedSource?
    /// The last completed burst, which may have started and ended between two polls. Never carried offline.
    private(set) var recentDecodeTps: Double?
    private(set) var recentPrefillTps: Double?
    private(set) var recentAt: Date?
    /// True when the reply carries any current-contract field (active-decode keys, even as null, or an explicit
    /// `speed_source`). A native Ladder (`speed_source` omitted or `native`) never falls back to client-side averages;
    /// `counter` and `legacy` fall back when all four averages are empty. Only an older Ladder, which sends none of
    /// those keys, is averaged here unconditionally.
    private(set) var hasActiveDecodeFields = false
    /// The endpoint this reading was fetched from. Kept in memory only, so the chart never joins two sources.
    var source: String?
    /// The reading is old or the usage fetch failed, which says nothing about whether Spark itself is reachable.
    private(set) var usageStale = false
    /// The kind of speed `tps` and the averages came from, carried through replies that cannot tell.
    private var speedKind: Measurement?
    /// The speed keys a reply carried, even as null. What it answered is never filled in from an earlier reply.
    private var declared: Set<CodingKeys> = []
    /// Speed fields whose JSON value was explicitly `null` (distinct from invalid/unbacked values dropped on decode).
    private var explicitNulls: Set<CodingKeys> = []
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
    /// Model identity remembered across unnamed intermediate replies, written only to the feed cache.
    private var carriedModels: [String] = []
    /// Speed source provenance remembered across intermediate replies that omit `speed_source`, written only to cache.
    private var carriedSpeedSource: SpeedSource?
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
        case speedSource = "speed_source", recentDecodeTps = "recent_decode_tps"
        case recentPrefillTps = "recent_prefill_tps", recentAt = "recent_at"
        // Dockside's own, written only to the feed cache.
        case usageStale = "dockside_usage_stale", speedKind = "dockside_speed_kind"
        case carriedAllMixed = "dockside_all_mixed", speedTimes = "dockside_speed_times"
        case carriedModels = "dockside_carried_models", carriedSpeedSource = "dockside_carried_speed_source"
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
        speedSource = (try? container.decodeIfPresent(String.self, forKey: .speedSource)).flatMap {
            SpeedSource(rawValue: $0.lowercased())
        }
        recentDecodeTps = Self.speed(container, .recentDecodeTps, positiveOnly: true)
        recentPrefillTps = Self.speed(container, .recentPrefillTps, positiveOnly: true)
        recentAt = UsageDate.parse(try? container.decodeIfPresent(String.self, forKey: .recentAt))
        hasActiveDecodeFields = speedSource != nil
            || [.decodeTps, .prefillTps, .phase, .decodeAt, .laneTps, .activeAvgTps, .activeSamples,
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
        carriedModels = (try? container.decodeIfPresent([String].self, forKey: .carriedModels)) ?? []
        carriedSpeedSource = (try? container.decodeIfPresent(String.self, forKey: .carriedSpeedSource))
            .flatMap { SpeedSource(rawValue: $0.lowercased()) }
        declared = Set([.tps, .activeAvgTps, .lastActiveAvgTps, .cleanAvgTps, .lastCleanAvgTps]
            .filter { container.contains($0) })
        explicitNulls = Set([.tps, .activeAvgTps, .lastActiveAvgTps, .cleanAvgTps, .lastCleanAvgTps]
            .filter { (try? container.decodeNil(forKey: $0)) == true })
        if speedSource == nil, carriedSpeedSource == nil, hasAffirmativeNativeTelemetry {
            carriedSpeedSource = .native
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reachable, forKey: .reachable)
        try container.encode(models, forKey: .models)
        // A speed answered with JSON null stays answered through the cache; dropped unbacked values do not become null.
        func encodeSpeed(_ value: Double?, _ key: CodingKeys) throws {
            if value != nil || explicitNulls.contains(key) { try container.encode(value, forKey: key) }
        }
        try encodeSpeed(tps, .tps)
        try container.encodeIfPresent(tpsAt.map(UsageDate.format), forKey: .tpsAt)
        // An explicit null keeps a cached reading from being taken for an older Ladder's.
        if hasActiveDecodeFields { try container.encode(decodeTps, forKey: .decodeTps) }
        try container.encodeIfPresent(prefillTps, forKey: .prefillTps)
        try container.encodeIfPresent(phase?.rawValue, forKey: .phase)
        try container.encodeIfPresent(decodeAt.map(UsageDate.format), forKey: .decodeAt)
        try container.encodeIfPresent(laneTps, forKey: .laneTps)
        try encodeSpeed(activeAvgTps, .activeAvgTps)
        try container.encodeIfPresent(activeAvgLaneTps, forKey: .activeAvgLaneTps)
        try container.encodeIfPresent(activeSamples, forKey: .activeSamples)
        try container.encodeIfPresent(activeWindowSeconds, forKey: .activeWindowSeconds)
        try encodeSpeed(lastActiveAvgTps, .lastActiveAvgTps)
        try container.encodeIfPresent(lastActiveAvgLaneTps, forKey: .lastActiveAvgLaneTps)
        try container.encodeIfPresent(lastActiveAt.map(UsageDate.format), forKey: .lastActiveAt)
        try encodeSpeed(cleanAvgTps, .cleanAvgTps)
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
        try container.encodeIfPresent(speedSource?.rawValue, forKey: .speedSource)
        try container.encodeIfPresent(recentDecodeTps, forKey: .recentDecodeTps)
        try container.encodeIfPresent(recentPrefillTps, forKey: .recentPrefillTps)
        try container.encodeIfPresent(recentAt.map(UsageDate.format), forKey: .recentAt)
        try container.encode(running, forKey: .running)
        try container.encode(waiting, forKey: .waiting)
        try container.encodeIfPresent(reportedLanesTotal, forKey: .lanesTotal)
        try container.encodeIfPresent(reportedLanesOurs, forKey: .lanesOurs)
        try container.encodeIfPresent(checkedAt.map(UsageDate.format), forKey: .checkedAt)
        if usageStale { try container.encode(true, forKey: .usageStale) }
        try container.encodeIfPresent(speedKind?.rawValue, forKey: .speedKind)
        if carriedAllMixed { try container.encode(true, forKey: .carriedAllMixed) }
        if speedTimes != SpeedTimes() { try container.encode(speedTimes, forKey: .speedTimes) }
        if !carriedModels.isEmpty { try container.encode(carriedModels, forKey: .carriedModels) }
        try container.encodeIfPresent(carriedSpeedSource?.rawValue, forKey: .carriedSpeedSource)
    }

    /// Takes over the speed times (and carried model identity when unnamed) of a status dropped from the same endpoint.
    mutating func recall(_ times: SpeedTimes, models savedModels: [String] = []) {
        speedTimes.merge(times)
        if normalizedModels.isEmpty, carriedModels.isEmpty, !savedModels.isEmpty {
            carriedModels = savedModels
        }
    }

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
    /// the last positive `tps` reading. A Ladder that says its speed is counter-backed or legacy, and has no average
    /// yet, gets the same stand-ins.
    func headline(plottedAverage: Double? = nil, plottedAt: Date? = nil) -> Headline? {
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
            if let value = positive(lastActiveAvgTps) {
                return Headline(value: value, source: .lastAverage, at: lastActiveAt, allMixed: carriedAllMixed)
            }
            guard speedSource == .counter || speedSource == .legacy,
                  [cleanAvgTps, activeAvgTps, lastCleanAvgTps, lastActiveAvgTps].allSatisfy({ $0 == nil })
            else { return nil }
        }
        // The plotted average is as old as its newest accepted sample, not as whatever speed was read since.
        if let value = positive(plottedAverage) {
            return Headline(value: value, source: .plottedAverage, at: plottedAt ?? speedTimes.decoded ?? tpsAt)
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

    /// Estimated decode tok/s displaced by each prefill tok/s: the dip the window measured beside prefill, else
    /// the ratio of the clean decode rate to the prefill rate. Clamped so an odd window never breaks the scale.
    var prefillDecodeCostFactor: Double {
        var factor = 1.0 / 8
        if let clean = cleanAvgTps, let mixed = mixedAvgTps, let prefill = mixedAvgPrefillTps, prefill > 0,
           clean > mixed {
            factor = (clean - mixed) / prefill
        } else if let clean = cleanAvgTps, let prefill = prefillAvgTps, clean > 0, prefill > 0 {
            factor = clean / prefill
        }
        return min(0.35, max(0.05, factor))
    }

    func estimatedDecodeCost(forPrefill prefill: Double) -> Double {
        prefill.isFinite && prefill > 0 ? prefill * prefillDecodeCostFactor : 0
    }

    /// What the chart records for this reading: live decoding, live prefill, or both. Nil is a break in the line.
    /// The estimate is fixed here, so a later window never rescales what is already plotted.
    func chartPoint(at now: Date) -> SparkPoint? {
        let decode = liveDecodeSpeed(at: now)
        let prefill = effectivePhase(at: now) == .idle ? nil : livePrefill(at: now)
        guard decode != nil || prefill != nil else { return nil }
        return SparkPoint(decode: decode ?? 0, prefill: prefill ?? 0,
                          prefillImpact: estimatedDecodeCost(forPrefill: prefill ?? 0))
    }

    /// The last completed burst, while this reply is fresh, idle, and the burst under a minute old. It is history for
    /// the chart only: it lights no lane and is never the live speed.
    func recentChartPoint(at now: Date) -> (point: SparkPoint, at: Date)? {
        guard reachable, !isStale(at: now), reportsIdle, let at = recentAt,
              Self.speedSampleAge.contains(now.timeIntervalSince(at)),
              recentDecodeTps != nil || recentPrefillTps != nil else { return nil }
        let prefill = recentPrefillTps ?? 0
        return (SparkPoint(decode: recentDecodeTps ?? 0, prefill: prefill,
                           prefillImpact: estimatedDecodeCost(forPrefill: prefill)), at)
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
        speedSource == .native || speedSource == .counter || decodeTps != nil || prefillTps != nil || phase != nil
            || [activeAvgTps, lastActiveAvgTps, cleanAvgTps, lastCleanAvgTps, mixedAvgTps, prefillAvgTps]
                .contains { $0 != nil }
    }

    /// The kind this reply's own fields describe, however old it is. An explicit legacy source wins over idle phase.
    private var declaredMeasurement: Measurement {
        if speedSource == .legacy { return .legacy }
        return hasNativeSpeed ? .native : .legacy
    }

    func measurement(at now: Date) -> Measurement? {
        if let speedSource { return speedSource == .legacy ? .legacy : .native }
        guard reachable, !isStale(at: now) else { return nil }
        // A partial current-contract reply with no speed_source, no native fields and no legacy tps proves no switch.
        if hasActiveDecodeFields, !hasNativeSpeed, tps == nil { return nil }
        return declaredMeasurement
    }

    var speedText: String? { headline().map { Self.speedString($0.value) } }

    /// Trailing name parts that describe a build rather than the model.
    private static let buildWords: Set<String> = [
        "derisked", "ablit", "abliterated", "obliterated", "fp8", "fp4", "mxfp4", "int4", "int8", "bf16", "fp16",
        "exl3", "exl2", "gguf", "awq", "gptq", "fitq", "fitq2", "instruct", "chat", "base", "preview", "latest"
    ]

    /// The model's name without its repository and build suffixes, at most three words, for tight rows.
    var shortModel: String? {
        guard let model = models.first else { return nil }
        let name = model.split(separator: "/").last.map(String.init) ?? model
        var parts = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        func matches(_ part: String, _ pattern: String) -> Bool {
            part.range(of: "^(?:\(pattern))$", options: [.regularExpression, .caseInsensitive]) != nil
        }
        while parts.count > 1, let last = parts.last,
              Self.buildWords.contains(last.lowercased()) || matches(last, #"\d{4}|\d{8}|\d+(\.\d+)?bpw"#)
                || (parts.count > 3 && matches(last, #"a\d+b"#)) {
            parts.removeLast()
        }
        return parts.isEmpty ? model : parts.prefix(3).joined(separator: " ")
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
    func bubbleStateText(at now: Date, short: Bool = false, headline chosenHeadline: Headline? = nil) -> String {
        let activeHeadline = chosenHeadline ?? headline()
        guard reachable, !isStale(at: now) else {
            guard let at = activeHeadline?.at else { return downWord(at: now) }
            return "\(downWord(at: now)) · \(Self.shortAge(of: at, at: now))"
        }
        if lanesTotal == 0 { return "no lanes" }
        guard hasActiveDecodeFields, let phase = effectivePhase(at: now) else {
            let state = stateText(at: now)
            guard hasActiveDecodeFields, let activeHeadline, let date = ageDate(of: activeHeadline, at: now) else {
                return state
            }
            // The average's age replaces the idle duration, so the row never carries two times.
            return "\(state.hasPrefix("idle") ? "idle" : state) · \(Self.shortAge(of: date, at: now))"
        }
        // The bubble reads mixed traffic as decoding; the hover card, zoomed card and VoiceOver name the throttle.
        var word = (phase == .mixed ? .decoding : phase).label
        if short {
            switch phase {
            case .decoding, .mixed: word = "Decode"
            case .prefilling: word = "Prefill"
            case .idle: break
            }
        }
        if let activeHeadline {
            if let date = ageDate(of: activeHeadline, at: now) { return "\(word) · \(Self.shortAge(of: date, at: now))" }
        } else if phase == .idle, let idleSince, now.timeIntervalSince(idleSince) >= 60 {
            return "\(word) · \(Int(now.timeIntervalSince(idleSince) / 60))m"
        }
        return word
    }

    /// Trimmed, non-empty model names, for comparing whether two replies describe the same loaded model set.
    var normalizedModels: Set<String> {
        Set(models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    /// Effective model identity, falling back to models carried across unnamed intermediate replies.
    var modelIdentity: Set<String> {
        let own = normalizedModels
        if !own.isEmpty { return own }
        return Set(carriedModels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    /// Raw model names to remember as identity when an intermediate reply omits `models`.
    var identityModels: [String] { normalizedModels.isEmpty ? carriedModels : models }

    /// True when this reply names models that differ from `earlier`'s model identity (including carried identity).
    private func switchedModels(from earlier: SparkStatus?) -> Bool {
        guard let earlier else { return false }
        let current = normalizedModels, prior = earlier.modelIdentity
        return !current.isEmpty && !prior.isEmpty && current != prior
    }

    /// Affirmative native telemetry (positive live rate or server average, not bare idle zeros), so an older native
    /// feed without `speed_source` establishes native provenance without misclassifying an omitted-source idle poll.
    private var hasAffirmativeNativeTelemetry: Bool {
        (decodeTps ?? 0) > 0 || (prefillTps ?? 0) > 0 || hasServerAverage
            || mixedAvgTps != nil || prefillAvgTps != nil
    }

    /// Effective speed source provenance: explicit source, else carried/inferred provenance resolved at decode time
    /// (so averages filled in later during offline carry never masquerade as fresh native evidence).
    var speedSourceIdentity: SpeedSource? { speedSource ?? carriedSpeedSource }

    /// True when this reply's own source evidence differs from `earlier`'s provenance.
    private func switchedSpeedSource(from earlier: SparkStatus?) -> Bool {
        guard let current = speedSourceIdentity, let prior = earlier?.speedSourceIdentity else { return false }
        return current != prior
    }

    /// True when Ladder reports a non-nil server-computed speed average on this status.
    var hasServerAverage: Bool {
        activeAvgTps != nil || lastActiveAvgTps != nil || cleanAvgTps != nil || lastCleanAvgTps != nil
    }

    /// True when a fresh reply (reachable or unreachable) explicitly resets every server decode speed and average to
    /// JSON null (e.g., same-mode counter engine switch on the same model, even if `/v1/models` failed or the first
    /// new reading is prefill-only).
    func isExplicitTelemetryReset(at now: Date) -> Bool {
        !usageStale && !isStale(at: now)
            && explicitNulls.isSuperset(of: [.tps, .activeAvgTps, .lastActiveAvgTps, .cleanAvgTps, .lastCleanAvgTps])
            && tps == nil && !hasServerAverage
            && recentDecodeTps == nil && liveDecodeSpeed(at: now) == nil
    }

    /// True when this reply omits `speed_source` and explicitly declares JSON null native averages.
    private var declaresExplicitNullAverages: Bool {
        speedSource == nil
            && !explicitNulls.isDisjoint(with: [.activeAvgTps, .lastActiveAvgTps, .cleanAvgTps, .lastCleanAvgTps])
            && [activeAvgTps, lastActiveAvgTps, cleanAvgTps, lastCleanAvgTps].allSatisfy { $0 == nil }
    }

    /// The status a poll result leaves on screen. A reading whose own `checkedAt` has gone stale stops
    /// showing live activity, and a partial offline reading keeps the models, lanes and last active average known.
    static func updated(after next: SparkStatus?, previous: SparkStatus?, at now: Date = Date()) -> SparkStatus? {
        // Nothing carries over from another endpoint, a different loaded model set, or a different engine source.
        // Same-endpoint model identity still carries across a source switch onto an unnamed reply.
        let sameEndpoint = next.map { previous?.source == $0.source } ?? true
        let priorModels = sameEndpoint && !(next?.switchedModels(from: previous) ?? false)
            ? (previous?.identityModels ?? []) : []
        let previous: SparkStatus? = if let next {
            sameEndpoint && !next.switchedModels(from: previous)
                && !next.switchedSpeedSource(from: previous) ? previous : nil
        } else {
            previous
        }
        var next = next
        if let previous { next?.speedTimes.merge(previous.speedTimes) }
        // Read from the reply's own time, before any speed is carried into it.
        // A time from the far future is no reading of anything, and would block every speed until it passed.
        if let reply = next, reply.reachable, !reply.hasActiveDecodeFields, reply.running == 0, let at = reply.tpsAt,
           now.timeIntervalSince(at) >= Self.speedSampleAge.lowerBound {
            next?.speedTimes.merge(SpeedTimes(idle: at))
        }
        if var next, next.reachable, !next.isStale(at: now) {
            if next.normalizedModels.isEmpty, !priorModels.isEmpty { next.carriedModels = priorModels }
            if next.speedSource == nil, next.carriedSpeedSource == nil, let prior = previous {
                next.carriedSpeedSource = prior.speedSourceIdentity
            }
            next.idleSince = next.reportsIdle ? previous?.idleSince ?? next.checkedAt ?? now : nil
            let kind = next.declaredMeasurement
            let sameKind = previous?.speedKind == nil || previous?.speedKind == kind
            if !sameKind { next.speedTimes.decoded = nil }
            next.speedKind = kind
            // An idle reply that leaves the speed out keeps the last one on screen, never one measured another way.
            // A current Ladder's null is its answer.
            if next.running == 0, next.tps == nil, sameKind,
               !((next.hasActiveDecodeFields || next.speedSource != nil) && next.declared.contains(.tps)),
               !next.declaresExplicitNullAverages {
                next.tps = previous?.tps
                next.tpsAt = previous?.tpsAt
            }
            if !next.hasActiveDecodeFields || next.speedSource == .counter || next.speedSource == .legacy {
                if next.liveDecodeSpeed(at: now) != nil {
                    next.speedTimes.merge(SpeedTimes(decoded: next.hasActiveDecodeFields ? next.readAt : next.tpsAt))
                } else if let recent = next.recentChartPoint(at: now), recent.point.decode > 0 {
                    next.speedTimes.merge(SpeedTimes(decoded: min(now, recent.at)))
                }
            }
            return next
        }
        // Ladder can provide its cached reading even before this Dockside process sees a live response.
        if var next, !next.models.isEmpty || next.tps != nil || next.hasActiveDecodeFields
            || next.speedSource != nil || next.running > 0 || next.waiting > 0
            || next.reportedLanesTotal != nil || next.reportedLanesOurs != nil {
            next.idleSince = next.running == 0 ? previous?.idleSince : nil
            var status = next.offline(keeping: previous)
            if status.normalizedModels.isEmpty, !priorModels.isEmpty { status.carriedModels = priorModels }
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
        let otherKind = (declaredMeasurement == .native && known.speedKind == .legacy)
            || (speedSource == .legacy && known.speedKind == .native)
        if otherKind || declared.contains(.lastCleanAvgTps) {
            (earlier.cleanAvgTps, earlier.lastCleanAvgTps, earlier.lastCleanAt) = (nil, nil, nil)
        }
        if otherKind || declared.contains(.lastActiveAvgTps) {
            (earlier.activeAvgTps, earlier.lastActiveAvgTps, earlier.lastActiveAt) = (nil, nil, nil)
        }
        if otherKind || ((hasActiveDecodeFields || speedSource != nil) && declared.contains(.tps))
            || (declaresExplicitNullAverages && (known.speedSource == .counter || known.speedSource == .legacy)) {
            (earlier.tps, earlier.tpsAt) = (nil, nil)
        }
        return earlier
    }

    /// This status as offline: no live activity, models, lanes and last average filled in from `known` where missing.
    private func offline(keeping known: SparkStatus?) -> SparkStatus {
        let ownSourceIdentity = speedSourceIdentity
        let known = (switchedModels(from: known) || switchedSpeedSource(from: known)) ? nil : known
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
        status.recentDecodeTps = nil
        status.recentPrefillTps = nil
        status.recentAt = nil
        var carriedSpeed = false
        // Offline, any average is a last one: keep it, with its time, to be shown dimmed with its age. The window's
        // prefill figures describe a window that is gone, so they are dropped.
        if status.lastCleanAvgTps == nil { status.lastCleanAvgTps = cleanAvgTps }
        if status.lastCleanAvgTps == nil, let earlier,
           let carried = earlier.cleanAvgTps ?? earlier.lastCleanAvgTps {
            status.lastCleanAvgTps = carried
            status.lastCleanAt = earlier.lastCleanAt
            carriedSpeed = true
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
        if status.lastActiveAvgTps == nil, let earlier,
           let carried = earlier.activeAvgTps ?? earlier.lastActiveAvgTps {
            status.lastActiveAvgTps = carried
            status.lastActiveAvgLaneTps = earlier.activeAvgLaneTps ?? earlier.lastActiveAvgLaneTps
            status.lastActiveAt = earlier.lastActiveAt
            carriedSpeed = true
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
        status.speedKind = speedSource == .legacy ? .legacy : hasNativeSpeed ? .native
            : known?.speedKind ?? speedKind ?? (hasActiveDecodeFields ? nil : .legacy)
        if status.models.isEmpty, let known { status.models = known.models }
        if status.normalizedModels.isEmpty, let known { status.carriedModels = known.identityModels }
        if status.tps == nil, let earlier, let carried = earlier.tps {
            status.tps = carried
            status.tpsAt = earlier.tpsAt
            carriedSpeed = true
        }
        status.speedSource = speedSource
            ?? ((carriedSpeed || !hasAffirmativeNativeTelemetry) && !declaresExplicitNullAverages
                ? known?.speedSource : nil)
        if status.speedSource == nil { status.carriedSpeedSource = ownSourceIdentity ?? known?.speedSourceIdentity }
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
    /// The speed times and model identity of the status a stop dropped, so showing Spark again cannot accept a speed
    /// first seen idle or leak an earlier model's speed across an unnamed reply.
    private var remembered: (url: URL, models: [String], identity: Set<String>, times: SparkStatus.SpeedTimes)?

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
        if let lastURL, let status {
            remembered = (lastURL, status.identityModels, status.modelIdentity, status.speedTimes)
        }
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
            if let saved = remembered, saved.url == url, let incoming = next {
                if !saved.identity.isEmpty, !incoming.normalizedModels.isEmpty, saved.identity != incoming.normalizedModels {
                    remembered = nil
                } else {
                    next?.recall(saved.times, models: saved.models)
                }
            }
            task = nil
            guard UsageClient.independentSparkURL(in: defaults) == url else { fetch(); return }
            schedule()
            let merged = SparkStatus.updated(after: next, previous: status, at: now())
            if merged != nil { remembered = nil }
            publish(merged)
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
        let sent = accounts ?? []
        let accounts = mergingAliases(in: sent, at: now)
        return uniqueFeedNames(names).flatMap { name -> [UsageReading] in
            let prior = configuredFeedReadings(previous, names: [name])
            let alias = geminiAlias(for: name)
            let fresh = readings(from: accounts, name: name, alias: alias, now: now)
            let account = feedAccount(in: accounts, name: name, alias: alias)
            return freshestWindows(cached: prior.filter { !isGone($0, from: account, sent: sent, prior: prior, fresh: fresh, at: now) },
                                   fresh: fresh, at: now)
        }
    }

    /// The accounts to save for a cold start: each window keeps its freshest current observation.
    static func lastGoodAccounts(after sent: [FeedAccount], previous: [FeedAccount],
                                 now: Date = Date()) -> [FeedAccount] {
        let accounts = mergingAliases(in: sent, at: now)
        var merged = accounts
        var matches: [Int: [FeedAccount]] = [:]
        for cached in previous {
            guard let name = cached.name else { continue }
            if let index = accountIndex(of: name, in: accounts) {
                matches[index, default: []].append(cached)
            } else if slottedWindows(of: cached, name: name, now: now).values.contains(where: { $0.reading.isCurrent(at: now) }) {
                merged.append(cached)
            }
        }
        for (index, group) in matches {
            let incoming = accounts[index]
            guard let name = incoming.name, var cached = group.first else { continue }
            // Gemini and Antigravity can both be cached for one incoming account; the freshest one leads.
            var prior: [Int: (window: FeedWindow, reading: UsageReading)] = [:]
            for account in group {
                let windows = slottedWindows(of: account, name: name, now: now)
                if cachedIsFresher(windows.values.map(\.reading), than: prior.values.map(\.reading), at: now) { cached = account }
                for (slot, entry) in windows {
                    if let held = prior[slot], !cachedIsFresher([entry.reading], than: [held.reading], at: now) { continue }
                    prior[slot] = (entry.window.dated(orAt: account.at), entry.reading)
                }
            }
            let priorRows = prior.values.map(\.reading)
            let fresh = slottedWindows(of: incoming, name: name, now: now)
            let freshRows = fresh.values.map(\.reading)
            let kept = prior.filter { slot, entry in
                cachedIsFresher([entry.reading], than: fresh[slot].map { [$0.reading] } ?? [], at: now)
                    && !isGone(entry.reading, from: incoming, sent: sent, prior: priorRows, fresh: freshRows, at: now)
            }
            guard !kept.isEmpty else { continue }
            let cachedLeads = cachedIsFresher(priorRows, than: freshRows, at: now)
            let lead = cachedLeads ? prior : fresh
            var account = cachedLeads ? cached : incoming
            account.windows = windowSlots.compactMap { slot in
                if let entry = kept[slot] { return entry.window }
                if let entry = fresh[slot], entry.reading.isCurrent(at: now) { return entry.window.dated(orAt: incoming.at) }
                return lead[slot]?.window
            }
            merged[index] = account
        }
        return merged
    }

    /// One reply's accounts with every Gemini and Antigravity entry merged into one. Each window keeps its freshest
    /// current observation, the freshest account supplies the rest, and a tie goes to the account sent first.
    private static func mergingAliases(in accounts: [FeedAccount], at now: Date) -> [FeedAccount] {
        let aliases = accounts.indices.filter { isGemini(accounts[$0]) }
        guard aliases.count > 1 else { return accounts }
        var lead = accounts[aliases[0]]
        var leadWindows: [Int: (window: FeedWindow, reading: UsageReading)] = [:]
        var freshest: [Int: (window: FeedWindow, reading: UsageReading)] = [:]
        for account in aliases.map({ accounts[$0] }) {
            let windows = slottedWindows(of: account, name: account.name ?? "", now: now)
                .mapValues { (window: $0.window.dated(orAt: account.at), reading: $0.reading) }
            if leadWindows.isEmpty || cachedIsFresher(windows.values.map(\.reading), than: leadWindows.values.map(\.reading), at: now) {
                (lead, leadWindows) = (account, windows)
            }
            for (slot, entry) in windows where cachedIsFresher([entry.reading], than: freshest[slot].map { [$0.reading] } ?? [], at: now) {
                freshest[slot] = entry
            }
        }
        lead.windows = windowSlots.compactMap { (freshest[$0] ?? leadWindows[$0])?.window }
        var merged = accounts
        merged[aliases[0]] = lead
        for index in aliases.dropFirst().reversed() { merged.remove(at: index) }
        return merged
    }

    private static func isGemini(_ account: FeedAccount) -> Bool {
        account.name.map(DocksideSettings.accountKey) == "gemini"
    }

    /// The incoming account a cached one belongs to: its own name first, then its Gemini or Antigravity alias.
    private static func accountIndex(of name: String, in accounts: [FeedAccount]) -> Int? {
        accounts.firstIndex { $0.name?.caseInsensitiveCompare(name) == .orderedSame }
            ?? accounts.firstIndex { $0.name.map(DocksideSettings.accountKey) == DocksideSettings.accountKey(name) }
    }

    /// Five-hour, weekly and Fable, in display order.
    private static let windowSlots = 0...2

    private static func slot(_ reading: UsageReading) -> Int { reading.hoverOnly ? 2 : reading.isFiveHour ? 0 : 1 }

    /// True when the account no longer reports a cached window. One date for the whole account covers the windows it
    /// leaves out as well; an account that dates its windows one by one says nothing about a missing one, and a reply
    /// older than the account's newest cached reading removes nothing. `sent` is the reply before its aliases merged,
    /// which still shows whether the feed dated the windows itself.
    private static func isGone(_ cached: UsageReading, from account: FeedAccount?, sent: [FeedAccount],
                               prior: [UsageReading], fresh: [UsageReading], at now: Date) -> Bool {
        guard let account, let snapshotAt = UsageDate.parse(account.at), let observedAt = cached.observedAt,
              fresh.contains(where: { !$0.hoverOnly && $0.isCurrent(at: now) }),
              !fresh.contains(where: { slot($0) == slot(cached) }),
              !(isGemini(account) ? sent.filter(isGemini) : [account])
                  .contains(where: { ($0.windows ?? []).contains { UsageDate.parse($0.measuredAt) != nil } }),
              !cachedIsFresher(prior, than: fresh, at: now) else { return false }
        return observedAt <= snapshotAt
    }

    /// True when the cached rows hold a current observation newer than any current incoming one; a tie goes to the
    /// incoming rows.
    private static func cachedIsFresher(_ cached: [UsageReading], than fresh: [UsageReading], at now: Date) -> Bool {
        guard let cachedAt = freshest(cached, at: now)?.observedAt else { return false }
        return freshest(fresh, at: now)?.observedAt.map { cachedAt > $0 } ?? true
    }

    private static func freshest(_ rows: [UsageReading], at now: Date) -> UsageReading? {
        rows.filter { $0.isCurrent(at: now) }.max { $0.observedAt! < $1.observedAt! }
    }

    /// Each window keeps its freshest current reading. The side with the newest observation leads: it supplies the
    /// account's identity, banked resets and telemetry, and any window neither side has a current reading for.
    private static func freshestWindows(cached: [UsageReading], fresh: [UsageReading], at now: Date) -> [UsageReading] {
        let lead = cachedIsFresher(cached, than: fresh, at: now) ? cached : fresh
        guard let identity = lead.first else { return [] }
        let rows = windowSlots.compactMap { index -> UsageReading? in
            let prior = cached.filter { slot($0) == index }, next = fresh.filter { slot($0) == index }
            if cachedIsFresher(prior, than: next, at: now) { return freshest(prior, at: now) }
            return freshest(next, at: now) ?? lead.first { slot($0) == index }
        }
        // An account's empty meter gives way to any five-hour or weekly window.
        let hasWindow = rows.contains { !$0.hoverOnly && $0.duration != nil }
        let base = baseLabel(identity)
        return rows.filter { !hasWindow || $0.duration != nil }.map { $0.adopting(identity, label: windowLabel($0, base: base)) }
    }

    /// The account's name without the window suffix.
    private static func baseLabel(_ reading: UsageReading) -> String {
        for (applies, suffix) in [(reading.hoverOnly, " Fable"), (reading.isFiveHour, " 5h")]
        where applies && reading.label.hasSuffix(suffix) {
            return String(reading.label.dropLast(suffix.count))
        }
        return reading.label
    }

    private static func windowLabel(_ reading: UsageReading, base: String) -> String {
        reading.hoverOnly ? "\(base) Fable" : reading.isFiveHour ? "\(base) 5h" : base
    }

    static func configuredFeedReadings(_ readings: [UsageReading], names: some Collection<String>) -> [UsageReading] {
        uniqueFeedNames(names).flatMap { name in
            let ids = [name, geminiAlias(for: name)].compactMap { $0.map { feedAccountID(for: $0).lowercased() } }
            return readings.filter { ids.contains($0.account?.lowercased() ?? "") }
        }
    }

    /// Gemini and Antigravity name one account; the first one listed stands for both.
    private static func uniqueFeedNames(_ names: some Collection<String>) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert(DocksideSettings.accountKey($0)).inserted }
    }

    private static func geminiAlias(for name: String) -> String? {
        switch name.lowercased() {
        case "gemini": "Antigravity"
        case "antigravity": "Gemini"
        default: nil
        }
    }

    /// Readings and per-account source status after the enabled sources are compared.
    struct MergedUsage {
        var readings: [UsageReading]
        var statuses: [String: AccountSourceStatus]
    }

    /// Each window of an account is compared across its enabled sources and the freshest current reading wins.
    static func mergedReadings(localClaude: [UsageReading], localT3: [UsageReading] = [],
                               localCodex: [UsageReading] = [], localGemini: [UsageReading] = [],
                               feed: [UsageReading], feedURL: URL?, feedAccountNames: [String],
                               enabledSources: (String) -> Set<UsageSource> = { Set(DocksideSettings.candidateSources(for: $0)) },
                               now: Date = Date()) -> [UsageReading] {
        merge(localClaude: localClaude, localT3: localT3, localCodex: localCodex, localGemini: localGemini,
              feed: feed, feedURL: feedURL, feedAccountNames: feedAccountNames,
              enabledSources: enabledSources, now: now).readings
    }

    /// The order a tie between equally fresh sources resolves in.
    private static let sourcePriority: [UsageSource] = [.feed, .claudeDesktopCache, .localT3Logs, .localCodexCLI,
                                                         .localAntigravityCLI]

    static let emptyClaude = [
        UsageReading.empty("Claude", provider: .claude, duration: 7 * 86400, account: claudeAccount)
    ]

    static func merge(localClaude: [UsageReading], localT3: [UsageReading] = [],
                      localCodex: [UsageReading] = [], localGemini: [UsageReading] = [],
                      feed: [UsageReading], feedURL: URL?, feedAccountNames: [String],
                      enabledSources: (String) -> Set<UsageSource> = { Set(DocksideSettings.candidateSources(for: $0)) },
                      now: Date = Date()) -> MergedUsage {
        let configured = feedURL == nil ? [] : feedAccountNames
        let feedKeys = Set(configured.map(DocksideSettings.accountKey))
        var entries: [(key: String, feedName: String?)] = []
        if !feedKeys.contains(claudeAccount) {
            entries.append((claudeAccount, nil))
            if !feedKeys.contains(codexAccount) { entries.append((codexAccount, nil)) }
        }
        for name in configured {
            let key = DocksideSettings.accountKey(name)
            entries.append((key, name))
            if key == claudeAccount, !feedKeys.contains(codexAccount) { entries.append((codexAccount, nil)) }
        }
        if !feedKeys.contains("gemini") { entries.append(("gemini", nil)) }
        var seen: Set<String> = []
        entries = entries.filter { seen.insert($0.key).inserted }

        var readings: [UsageReading] = []
        var statuses: [String: AccountSourceStatus] = [:]
        for (key, feedName) in entries {
            let chosen = enabledSources(key).intersection(DocksideSettings.candidateSources(for: key))
                .filter { $0 != .feed || feedName != nil }
            var status = AccountSourceStatus(enabledSources: enabledSources(key)
                .intersection(DocksideSettings.candidateSources(for: key)))
            var rows: [UsageSource: [UsageReading]] = [:]
            for source in chosen {
                switch source {
                case .feed: rows[source] = feedName.map { configuredFeedReadings(feed, names: [$0]) } ?? []
                case .claudeDesktopCache: rows[source] = localClaude
                case .localT3Logs: rows[source] = localT3
                case .localCodexCLI: rows[source] = localCodex.filter { !$0.hoverOnly && $0.isCurrent(at: now) }
                case .localAntigravityCLI: rows[source] = localGemini
                }
                if let seenAt = latestObservation(in: rows[source] ?? []) { status.perSourceObservedAt[source] = seenAt }
            }
            let ordered = sourcePriority.filter { rows[$0] != nil }
            var winners: [(source: UsageSource, reading: UsageReading)?] = [nil, nil, nil]
            for source in ordered {
                for row in rows[source] ?? [] where row.isCurrent(at: now) {
                    let index = slot(row)
                    if let best = winners[index], best.reading.observedAt! >= row.observedAt! { continue }
                    winners[index] = (source, row)
                }
            }
            let resolved = winners.map { winner -> UsageReading? in
                guard let winner else { return nil }
                guard winner.source != .feed,
                      let fed = rows[.feed]?.first(where: { slot($0) == slot(winner.reading) }) else { return winner.reading }
                return winner.reading.carryingMetadata(from: fed)
            }
            var shown: [UsageReading]
            if let primary = winners[1] ?? winners[0] {
                shown = resolved.compactMap { $0 }
                status.activeSource = primary.source
                status.activeObservedAt = primary.reading.observedAt
            } else {
                let stale = ordered.filter { status.perSourceObservedAt[$0] != nil }
                    .max { status.perSourceObservedAt[$0]! < status.perSourceObservedAt[$1]! }
                let fallback = stale.flatMap { rows[$0] } ?? ordered.lazy.compactMap { rows[$0] }.first { !$0.isEmpty } ?? []
                shown = fallback.filter { !$0.hoverOnly }
                shown += resolved[2].map { [$0] } ?? fallback.filter(\.hoverOnly)
            }
            if chosen.contains(.feed), let feedName {
                shown = bound(shown, to: feedName, identity: rows[.feed]?.first)
            }
            if dormantUntilCurrent.contains(key) { shown = shown.filter { $0.isCurrent(at: now) } }
            readings += shown
            statuses[key] = status
        }
        return MergedUsage(readings: readings, statuses: statuses)
    }

    private static func bound(_ readings: [UsageReading], to name: String,
                              identity: UsageReading?) -> [UsageReading] {
        let id = feedAccountID(for: name)
        // A cached feed row keeps its own casing, and local rows must group with it.
        let known = identity.flatMap { $0.account?.caseInsensitiveCompare(id) == .orderedSame ? $0 : nil }
        let account = known?.account ?? id
        let base = known.map(baseLabel) ?? feedDisplayName(for: name)
        return readings.map { reading in
            if reading.isFromFeed, reading.account == account { return reading }
            return reading.boundToFeed(label: windowLabel(reading, base: base), provider: identity?.provider ?? reading.provider, account: account,
                                       isAnthropic: identity?.isAnthropicFeedAccount ?? reading.isAnthropicFeedAccount)
        }
    }

    /// Reads Claude's weekly and five-hour numbers T3 Code logged on this Mac.
    static func fetchT3Logs(reader: T3ProviderLogReader) async -> ReadResult {
        let result = await Task.detached(priority: .utility) { reader.read() }.value
        guard case .reading(let observation) = result else { return .unavailable }
        return .readings(t3Readings(from: observation))
    }

    /// A log's tail can hold a newer event for one window alone, so the other windows keep their last current reading.
    static func t3Readings(after result: ReadResult, previous: [UsageReading], now: Date = Date()) -> [UsageReading] {
        guard case .readings(let readings) = result else { return previous }
        return freshestWindows(cached: previous, fresh: readings, at: now)
    }

    static func t3Readings(from observation: T3ProviderLogReader.Observation) -> [UsageReading] {
        var readings: [UsageReading] = []
        if let window = observation.fiveHour {
            readings.append(UsageReading(label: "Claude 5h", provider: .claude, duration: 5 * 3600, used: window.used,
                                         resetsAt: window.resetsAt, observedAt: window.observedAt, stateIsOK: true,
                                         account: claudeAccount))
        }
        if let window = observation.sevenDay {
            readings.append(UsageReading(label: "Claude", provider: .claude, duration: 7 * 86400, used: window.used,
                                         resetsAt: window.resetsAt, observedAt: window.observedAt, stateIsOK: true,
                                         account: claudeAccount, isWeekly: true))
        } else {
            readings.append(.empty("Claude", provider: .claude, duration: 7 * 86400, account: claudeAccount))
        }
        if let window = observation.fable {
            readings.append(UsageReading(label: "Claude Fable", provider: .claude, duration: 7 * 86400,
                                         used: window.used, resetsAt: window.resetsAt, observedAt: window.observedAt,
                                         stateIsOK: true, hoverOnly: true, account: claudeAccount))
        }
        return readings
    }

    /// Lean providers stay hidden until the feed carries a current reading for them.
    static let dormantUntilCurrent: Set<String> = ["grok", "deepseek", "openrouter"]

    private static func latestObservation(in readings: [UsageReading]) -> Date? {
        readings.compactMap { $0.stateIsOK ? $0.observedAt : nil }.max()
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

    static func fetchAntigravity(at path: String? = nil, timeout: Duration = .seconds(15)) async -> ReadResult {
        guard !Task.isCancelled else { return .unavailable }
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

    private static func feedDisplayName(for name: String) -> String {
        switch name.lowercased() {
        case claudeAccount: "Claude"
        case codexAccount: "Codex"
        case "grok": "Grok"
        case "deepseek": "DeepSeek"
        case "openrouter": "OpenRouter"
        default: name
        }
    }

    private static func readings(from accounts: [FeedAccount], name: String, alias: String? = nil, now: Date) -> [UsageReading] {
        feedRows(from: accounts, name: name, alias: alias, now: now).map { $0.markedFromFeed() }
    }

    private static func feedAccount(in accounts: [FeedAccount], name: String, alias: String?) -> FeedAccount? {
        accounts.first { $0.name?.caseInsensitiveCompare(name) == .orderedSame }
            ?? alias.flatMap { alias in accounts.first { $0.name?.caseInsensitiveCompare(alias) == .orderedSame } }
    }

    private static func feedRows(from accounts: [FeedAccount], name: String, alias: String? = nil, now: Date) -> [UsageReading] {
        let account = feedAccount(in: accounts, name: name, alias: alias)
        let provider = feedProvider(for: name, color: account?.color)
        let displayName = feedDisplayName(for: name)
        let accountID = feedAccountID(for: name)
        guard let account else {
            return [UsageReading.empty(displayName, provider: provider, account: accountID,
                                       isAnthropicFeedAccount: provider == .claude)]
        }
        let rows = slottedWindows(of: account, name: name, now: now).sorted { $0.key < $1.key }.map(\.value.reading)
        // A Fable window never takes the place of a reading the account would show
        // without it: with no five-hour and no weekly window the account keeps its
        // one empty meter, and the Fable row follows it in the hover card only.
        guard rows.contains(where: { !$0.hoverOnly }) else {
            return [UsageReading.empty(displayName, provider: provider, account: accountID, bankedResets: account.resets,
                                       isAnthropicFeedAccount: isAnthropic(account, name: name),
                                       telemetry: account.telemetry)] + rows
        }
        return rows
    }

    private static func isAnthropic(_ account: FeedAccount, name: String) -> Bool {
        name.lowercased() == claudeAccount || account.maker?.caseInsensitiveCompare("Anthropic") == .orderedSame
    }

    private static func feedProvider(for name: String, color: String?) -> UsageReading.Provider {
        switch name.lowercased() {
        case claudeAccount: color.map { .feed(colorHex: $0) } ?? .claude
        case codexAccount: .codex
        case "gemini", "antigravity": .gemini
        case "grok": .grok
        case "deepseek": .deepseek
        case "openrouter": .openrouter
        default: .feed(colorHex: color)
        }
    }

    /// The feed window that fills each slot of the account, with its reading; the first current one wins a slot.
    private static func slottedWindows(of account: FeedAccount, name: String,
                                       now: Date) -> [Int: (window: FeedWindow, reading: UsageReading)] {
        let provider = feedProvider(for: name, color: account.color)
        let displayName = feedDisplayName(for: name)
        let observedAt = UsageDate.parse(account.at)
        var slots: [Int: (window: FeedWindow, reading: UsageReading)] = [:]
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
                                   account: feedAccountID(for: name), isWeekly: order == 1, bankedResets: account.resets,
                                   isAnthropicFeedAccount: isAnthropic(account, name: name),
                                   series: UsageSamplePoint.points(window.series), telemetry: account.telemetry)
            if let prior = slots[order], prior.reading.isCurrent(at: now) || !row.isCurrent(at: now) { continue }
            slots[order] = (window, row)
        }
        return slots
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
    fileprivate(set) var windows: [FeedWindow]?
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
    private(set) var measuredAt: String?
    /// Optional measured points, each `[unixSeconds, usedPercent]`; absent in feeds that send none.
    let series: [[Double]]?

    private enum CodingKeys: String, CodingKey { case label, used, resetsAt, durationMins, measuredAt, series }

    /// This window with its own valid measurement time, else its account's, so it can move to a newer account entry.
    fileprivate func dated(orAt at: String?) -> FeedWindow {
        var copy = self
        if UsageDate.parse(measuredAt) == nil { copy.measuredAt = at }
        return copy
    }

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
