import CoreFoundation
import Darwin
import Foundation
import os

struct BankedReset: Decodable, Equatable {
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

    var expiryDateText: String { expiresAt.formatted(.dateTime.month(.abbreviated).day()) }

    var expiryLine: String { "\(title) · expires \(expiryDateText)" }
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
    /// True for the reading an account's weekly window made, the one meter a Fable sub-bar can sit under.
    let isWeekly: Bool
    /// The account's banked resets, when supplied by the source.
    let bankedResets: [BankedReset]?
    let isAnthropicFeedAccount: Bool

    init(label: String, provider: Provider, duration: TimeInterval?, used: Double?,
         resetsAt: Date?, observedAt: Date?, stateIsOK: Bool, hoverOnly: Bool = false,
         account: String? = nil, isWeekly: Bool = false, bankedResets: [BankedReset]? = nil,
         isAnthropicFeedAccount: Bool = false) {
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

    /// The reset countdown in its largest unit only: "3d", "2h", "47m".
    func compactReset(at now: Date = Date()) -> String? {
        guard isCurrent(at: now), let resetsAt else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0, let roundedMinutes = Int(exactly: (remaining / 60).rounded(.towardZero)) else { return nil }
        let minutes = max(1, roundedMinutes)
        if minutes >= 24 * 60 { return "\(minutes / (24 * 60))d" }
        if minutes >= 60 { return "\(minutes / 60)h" }
        return "\(minutes)m"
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
                      isAnthropicFeedAccount: Bool = false) -> UsageReading {
        UsageReading(label: label, provider: provider, duration: duration, used: nil,
                     resetsAt: nil, observedAt: nil, stateIsOK: false, account: account, bankedResets: bankedResets,
                     isAnthropicFeedAccount: isAnthropicFeedAccount)
    }
}

@MainActor
final class UsagePoller {
    private let onReadings: ([UsageReading]) -> Void
    private let defaults: UserDefaults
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
    private var codexReadings: [UsageReading] = []
    private var antigravityReadings: [UsageReading] = []
    private var lastPublished: [UsageReading]?

    private static let emptyClaude = [
        UsageReading.empty("Claude", provider: .claude, duration: 7 * 86400, account: UsageClient.claudeAccount)
    ]

    init(defaults: UserDefaults = .standard,
         claudeCacheDirectory: URL = ClaudeDesktopUsageCache.defaultDirectory,
         onReadings: @escaping ([UsageReading]) -> Void) {
        self.defaults = defaults
        self.onReadings = onReadings
        claudeCache = ClaudeDesktopUsageCache(directory: claudeCacheDirectory,
                                              organizationID: UsageClient.claudeOrganizationID(in: defaults))
        claudeReadings = Self.emptyClaude
    }

    func start() {
        publish()
        fetchClaude()
        fetchFeed()
        fetchCodex()
        fetchAntigravity()
    }

    func stop() {
        claudeTimer?.invalidate()
        feedTimer?.invalidate()
        codexTimer?.invalidate()
        antigravityTimer?.invalidate()
        claudeTimer = nil
        feedTimer = nil
        codexTimer = nil
        antigravityTimer = nil
        claudeTask?.cancel()
        feedTask?.cancel()
        codexTask?.cancel()
        antigravityTask?.cancel()
        claudeTask = nil
        feedTask = nil
        codexTask = nil
        antigravityTask = nil
    }

    private func fetchClaude() {
        guard claudeTask == nil else { return }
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
        let url = UsageClient.feedURL(in: defaults)
        feedTask = Task {
            let accounts: [FeedAccount]?
            if let url {
                accounts = await UsageClient.fetchFeed(from: url)
            } else {
                accounts = nil
            }
            guard !Task.isCancelled else { return }
            feedTask = nil
            guard UsageClient.feedURL(in: defaults) == url, lastFeedURL == url else {
                fetchFeed()
                return
            }
            if url != nil {
                let names = UsageClient.feedAccountNames(in: defaults)
                feedReadings = UsageClient.feedReadings(after: accounts, previous: feedReadings, names: names)
            }
            feedTimer?.invalidate()
            feedTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchFeed() }
            }
            publish()
        }
        if lastFeedURL != url { publish() }
    }

    private func fetchCodex(at path: String? = nil) {
        guard codexTask == nil else { return }
        codexTask = Task {
            let result = await UsageClient.fetchCodex(at: path)
            guard !Task.isCancelled else { return }
            codexTask = nil
            codexReadings = UsageClient.codexReadings(after: result, previous: codexReadings)
            codexTimer?.invalidate()
            codexTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchCodex() }
            }
            publish()
        }
    }

    private func fetchAntigravity(at path: String? = nil) {
        guard antigravityTask == nil else { return }
        antigravityTask = Task {
            let result = await UsageClient.fetchAntigravity(at: path, defaults: defaults)
            guard !Task.isCancelled else { return }
            antigravityTask = nil
            antigravityReadings = UsageClient.antigravityReadings(after: result, previous: antigravityReadings)
            antigravityTimer?.invalidate()
            antigravityTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchAntigravity() }
            }
            publish()
        }
    }

    private func publish() {
        let feedURL = UsageClient.feedURL(in: defaults)
        let feedAccountNames = UsageClient.feedAccountNames(in: defaults)
        if lastFeedURL != feedURL {
            lastFeedURL = feedURL
            feedReadings = []
        }
        feedReadings = UsageClient.configuredFeedReadings(feedReadings, names: feedAccountNames)
        if !antigravityReadings.isEmpty && UsageClient.feedCoversAntigravity(url: feedURL, names: feedAccountNames) {
            antigravityReadings = []
        }
        let readings = UsageClient.mergedReadings(localClaude: claudeReadings, localCodex: codexReadings, feed: feedReadings,
                                                  feedURL: feedURL, feedAccountNames: feedAccountNames)
            + antigravityReadings
        guard lastPublished != readings else { return }
        lastPublished = readings
        onReadings(readings)
    }
}

struct SparkStatus: Decodable, Equatable {
    private(set) var reachable: Bool
    private(set) var models: [String]
    let tps: Double?
    let tpsAt: Date?
    private(set) var running: Int
    private(set) var waiting: Int
    private(set) var lanesTotal: Int
    private(set) var lanesOurs: Int
    let checkedAt: Date?
    private(set) var idleSince: Date?
    /// True when the source reported its own lane counts rather than the decoder's defaults.
    private(set) var lanesReported = false

    /// A successful reading older than this no longer counts as live.
    static let staleAfter: TimeInterval = 180

    private enum CodingKeys: String, CodingKey {
        case reachable, models, tps, running, waiting
        case tpsAt = "tps_at", lanesTotal = "lanes_total", lanesOurs = "lanes_ours", checkedAt = "checked_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try container.decode(Bool.self, forKey: .reachable)
        models = try container.decodeIfPresent([String].self, forKey: .models) ?? []
        tps = try container.decodeIfPresent(Double.self, forKey: .tps)
        tpsAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .tpsAt))
        running = max(0, try container.decodeIfPresent(Int.self, forKey: .running) ?? 0)
        waiting = max(0, try container.decodeIfPresent(Int.self, forKey: .waiting) ?? 0)
        lanesTotal = max(1, try container.decodeIfPresent(Int.self, forKey: .lanesTotal) ?? 4)
        lanesOurs = max(0, try container.decodeIfPresent(Int.self, forKey: .lanesOurs) ?? 0)
        lanesReported = container.contains(.lanesTotal)
        checkedAt = UsageDate.parse(try container.decodeIfPresent(String.self, forKey: .checkedAt))
    }

    var speedText: String? { tps.map { $0.formatted(.number.precision(.fractionLength(1))) } }

    func stateText(at now: Date) -> String {
        guard reachable else { return "offline" }
        if running > 0 { return "\(running) of \(lanesTotal) busy" }
        guard let idleSince, now.timeIntervalSince(idleSince) >= 60 else { return "idle" }
        return "idle \(Int(now.timeIntervalSince(idleSince) / 60))m"
    }

    /// The status a poll result leaves on screen. A reading whose own `checkedAt` has gone stale stops
    /// showing live activity, and a partial offline reading keeps the models and lanes already known.
    static func updated(after next: SparkStatus?, previous: SparkStatus?, at now: Date = Date()) -> SparkStatus? {
        if var next, next.reachable, !next.isStale(at: now) {
            if next.running == 0 {
                next.idleSince = previous?.idleSince ?? next.checkedAt ?? now
            }
            return next
        }
        // Ladder can provide its cached reading even before this Dockside process sees a live response.
        if var next, !next.models.isEmpty || next.tps != nil || next.running > 0 || next.waiting > 0 {
            next.idleSince = next.running == 0 ? previous?.idleSince : nil
            return next.offline(keeping: previous)
        }
        return previous?.offline(keeping: nil)
    }

    private func isStale(at now: Date) -> Bool {
        checkedAt.map { now.timeIntervalSince($0) > Self.staleAfter } ?? false
    }

    /// This status as offline: no live activity, models and lanes filled in from `known` where missing.
    private func offline(keeping known: SparkStatus?) -> SparkStatus {
        var status = self
        status.reachable = false
        status.running = 0
        status.waiting = 0
        if status.models.isEmpty, let known { status.models = known.models }
        if !status.lanesReported, let known {
            status.lanesTotal = known.lanesTotal
            status.lanesOurs = known.lanesOurs
            status.lanesReported = known.lanesReported
        }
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
    }

    private func fetch() {
        let url = UsageClient.sparkURL(in: defaults)
        if lastURL != url {
            lastURL = url
            publish(nil)
        }
        guard let url else { schedule(); return }
        task = Task { [weak self, session] in
            let next = await UsageClient.fetchSpark(from: url, session: session)
            guard let self, !Task.isCancelled else { return }
            task = nil
            guard UsageClient.sparkURL(in: defaults) == url else { fetch(); return }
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

private enum UsageClient {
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
        config.timeoutIntervalForResource = 20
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

    static func fetchFeed(from url: URL) async -> [FeedAccount]? {
        let feed: UsageFeed? = await fetchJSON(from: url, session: feedSession)
        return feed?.accounts
    }

    static func fetchSpark(from url: URL, session: URLSession? = nil) async -> SparkStatus? {
        struct Envelope: Decodable { let spark: SparkStatus? }
        let response: Envelope? = await fetchJSON(from: url, session: session ?? feedSession)
        return response?.spark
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
        names.flatMap { name -> [UsageReading] in
            let prior = configuredFeedReadings(previous, names: [name])
            let fresh = readings(from: accounts ?? [], name: name, now: now)
            guard prior.contains(where: { !$0.hoverOnly && $0.isCurrent(at: now) }) else { return fresh }
            guard fresh.contains(where: { !$0.hoverOnly && $0.isCurrent(at: now) }) else { return prior }
            if let priorAt = latestObservation(in: prior), let freshAt = latestObservation(in: fresh), priorAt > freshAt {
                return prior
            }
            return fresh
        }
    }

    static func configuredFeedReadings(_ readings: [UsageReading], names: some Collection<String>) -> [UsageReading] {
        names.flatMap { name in
            let accountID = feedAccountID(for: name)
            return readings.filter { $0.account?.caseInsensitiveCompare(accountID) == .orderedSame }
        }
    }

    static func mergedReadings(localClaude: [UsageReading], localCodex: [UsageReading] = [],
                               feed: [UsageReading], feedURL: URL?,
                               feedAccountNames: [String], now: Date = Date()) -> [UsageReading] {
        let currentLocalCodex = localCodex.filter { !$0.hoverOnly && $0.isCurrent(at: now) }
        guard feedURL != nil else { return localClaude + currentLocalCodex }
        let accounts = feedAccountNames.map { $0.lowercased() }
        let includesClaude = accounts.contains(claudeAccount)
        let claude = includesClaude
            ? preferredClaudeReadings(local: localClaude, feed: configuredFeedReadings(feed, names: [claudeAccount]), now: now)
            : localClaude
        let codexAfterClaude = accounts.contains(codexAccount) ? [] : currentLocalCodex
        let first = includesClaude ? [] : claude + codexAfterClaude
        return first + feedAccountNames.flatMap { name -> [UsageReading] in
            switch name.lowercased() {
            case claudeAccount:
                return claude + codexAfterClaude
            case codexAccount where !currentLocalCodex.isEmpty:
                return currentLocalCodex
            default:
                let rows = configuredFeedReadings(feed, names: [name])
                return dormantUntilCurrent.contains(name.lowercased()) ? rows.filter { $0.isCurrent(at: now) } : rows
            }
        }
    }

    /// Lean providers stay hidden until the feed carries a current reading for them.
    static let dormantUntilCurrent: Set<String> = ["grok", "deepseek", "openrouter"]

    private static func preferredClaudeReadings(local: [UsageReading], feed: [UsageReading], now: Date) -> [UsageReading] {
        let localIsCurrent = local.contains { !$0.hoverOnly && $0.isCurrent(at: now) }
        let feedIsCurrent = feed.contains { !$0.hoverOnly && $0.isCurrent(at: now) }
        if localIsCurrent != feedIsCurrent {
            return localIsCurrent ? local : feed
        }
        if let localAt = latestObservation(in: local),
           latestObservation(in: feed).map({ localAt > $0 }) ?? true {
            return local
        }
        return feed.isEmpty ? local : feed
    }

    private static func latestObservation(in readings: [UsageReading]) -> Date? {
        readings.compactMap { $0.stateIsOK ? $0.observedAt : nil }.max()
    }

    static func feedCoversAntigravity(url: URL?, names: [String]) -> Bool {
        url != nil && names.contains { ["gemini", "antigravity"].contains($0.lowercased()) }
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
        let run = OSAllocatedUnfairLock(initialState: CLIRun())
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
    static func codexOutput(at path: String, run: OSAllocatedUnfairLock<CLIRun>,
                            timeout: Duration = .seconds(15)) async -> Data? {
        guard let output = usagePipe() else { return nil }
        guard let input = usagePipe(nonblockingRead: false) else {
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
            && spawnUsageCLI(at: path, arguments: ["app-server"], input: input, output: output,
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
                    pending.append(contentsOf: buffer.prefix(count))
                    while let newline = pending.firstIndex(of: 0x0A) {
                        let line = pending.prefix(upTo: newline)
                        if (try? decoder.decode(CodexReply.ID.self, from: line))?.id == 2 { return line }
                        pending.removeSubrange(pending.startIndex...newline)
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
        let run = OSAllocatedUnfairLock(initialState: CLIRun())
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

    /// Only `reap()` waits on `pid`, under the run lock, so the kernel cannot recycle it while it is stored.
    struct CLIRun {
        var pid: pid_t?
        var cancelled = false
        var exitStatus: Int32?

        func terminate(using signal: Int32) {
            if let pid { kill(-pid, signal) }
        }

        mutating func reap() {
            guard let pid else { return }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
            guard result != 0 else { return }
            // A signal death, or a child that is no longer ours, is a failure.
            exitStatus = result == pid && (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
            self.pid = nil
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

    private typealias PipeEnds = (read: Int32, write: Int32)

    private static func usagePipe(nonblockingRead: Bool = true) -> PipeEnds? {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        // With stdio closed (a launchd GUI app) pipe() can return fds 0-2, which the child's dup2/close
        // file actions below would clobber, so move both ends above stderr.
        for index in ends.indices where ends[index] <= STDERR_FILENO {
            let moved = fcntl(ends[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
            guard moved != -1 else {
                ends.forEach { close($0) }
                return nil
            }
            close(ends[index])
            ends[index] = moved
        }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        // Close-on-exec keeps other spawns from holding the pipe open. Only the parent reads non-blocking.
        guard fcntl(readEnd, F_SETFD, FD_CLOEXEC) != -1, fcntl(writeEnd, F_SETFD, FD_CLOEXEC) != -1,
              !nonblockingRead || fcntl(readEnd, F_SETFL, O_NONBLOCK) != -1 else {
            ends.forEach { close($0) }
            return nil
        }
        return (readEnd, writeEnd)
    }

    private static func spawnUsageCLI(at path: String, arguments: [String], input: PipeEnds? = nil,
                                      output: PipeEnds, searchPath: String? = nil,
                                      run: OSAllocatedUnfairLock<CLIRun>) -> Bool {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGPIPE)
        let stdin = if let input {
            posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        let ready = stdin == 0
            && posix_spawn_file_actions_adddup2(&actions, output.write, STDOUT_FILENO) == 0
            && posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
            && posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
                                                          | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP)) == 0
            && posix_spawnattr_setpgroup(&attributes, 0) == 0
            && posix_spawnattr_setsigmask(&attributes, &noSignals) == 0
            && posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0
        guard ready else { return false }
        let descriptors = [output.read, output.write] + (input.map { [$0.read, $0.write] } ?? [])
        for descriptor in descriptors {
            guard posix_spawn_file_actions_addclose(&actions, descriptor) == 0 else { return false }
        }
        let strings = ([path] + arguments).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard strings.allSatisfy({ $0 != nil }) else { return false }
        let argv = strings + [nil]

        let pathEntry = searchPath.flatMap { strdup("PATH=\($0)") }
        defer { free(pathEntry) }
        var environment: [UnsafeMutablePointer<CChar>?] = []
        if let pathEntry {
            environment.append(pathEntry)
            var entry = environ
            while let variable = entry.pointee {
                if strncmp(variable, "PATH=", 5) != 0 { environment.append(variable) }
                entry = entry.advanced(by: 1)
            }
            environment.append(nil)
        }

        return run.withLockUnchecked { state in
            guard !state.cancelled else { return false }
            var pid: pid_t = 0
            let status = if environment.isEmpty {
                posix_spawn(&pid, path, &actions, &attributes, argv, environ)
            } else {
                posix_spawn(&pid, path, &actions, &attributes, argv, environment)
            }
            guard status == 0 else { return false }
            state.pid = pid
            return true
        }
    }

    /// Runs `agy usage --json` without ever blocking a cooperative thread on the child, and reaps it before returning.
    static func antigravityOutput(at path: String, run: OSAllocatedUnfairLock<CLIRun>,
                                  timeout: Duration = .seconds(15)) async -> Data? {
        guard let stdoutPipe = usagePipe() else { return nil }
        defer { close(stdoutPipe.read) }
        // The suspending clock stops during Mac sleep, so a call in flight across sleep is not expired.
        let deadline = SuspendingClock.now + timeout
        let launched = spawnUsageCLI(at: path, arguments: ["usage", "--json"], output: stdoutPipe, run: run)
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
    private static func terminateAndReap(_ run: OSAllocatedUnfairLock<CLIRun>, using signal: Int32) async {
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
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            }
        }.value
    }

    private static func reaped(_ run: OSAllocatedUnfairLock<CLIRun>) -> Bool {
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

    private static func readings(from accounts: [FeedAccount], name: String, now: Date) -> [UsageReading] {
        let account = accounts.first { $0.name?.caseInsensitiveCompare(name) == .orderedSame }
        let provider: UsageReading.Provider
        let displayName: String
        switch name.lowercased() {
        case claudeAccount:
            provider = .claude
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
        let isAnthropic = provider == .claude || account.maker?.caseInsensitiveCompare("Anthropic") == .orderedSame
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
                                   resetsAt: UsageDate.parse(window.resetsAt), observedAt: observedAt,
                                   stateIsOK: account.state == "ok", hoverOnly: order == 2,
                                   account: accountID, isWeekly: order == 1, bankedResets: account.resets,
                                   isAnthropicFeedAccount: isAnthropic)
            if let prior = rowsByOrder[order], prior.isCurrent(at: now) || !row.isCurrent(at: now) { continue }
            rowsByOrder[order] = row
        }
        let rows = rowsByOrder.sorted { $0.key < $1.key }.map(\.value)
        // A Fable window never takes the place of a reading the account would show
        // without it: with no five-hour and no weekly window the account keeps its
        // one empty meter, and the Fable row follows it in the hover card only.
        guard rows.contains(where: { !$0.hoverOnly }) else {
            return [UsageReading.empty(displayName, provider: provider, account: accountID, bankedResets: account.resets,
                                       isAnthropicFeedAccount: isAnthropic)] + rows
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
    let accounts: [FeedAccount]?
    private enum CodingKeys: String, CodingKey { case accounts }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try container.decodeIfPresent([UsageElement<FeedAccount>].self, forKey: .accounts)?
            .compactMap(\.value)
    }
}

private struct UsageElement<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

struct FeedAccount: Decodable {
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

    private enum CodingKeys: String, CodingKey {
        case name, maker, state, at, color, windows, resets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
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

struct FeedWindow: Decodable {
    let label: String?
    let used: Double?
    let resetsAt: String?
    let durationMins: Double?

    private enum CodingKeys: String, CodingKey { case label, used, resetsAt, durationMins }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        used = try container.decodeIfPresent(Double.self, forKey: .used)
        resetsAt = try container.decodeIfPresent(String.self, forKey: .resetsAt)
        let minutes = try? container.decode(Double.self, forKey: .durationMins)
        durationMins = minutes.flatMap { $0.isFinite ? $0 : nil }
    }
}
