import CryptoKit
import Foundation

/// Usage points per account window, kept so the AI Usage overlay can draw how the week has gone.
/// Keeps a point when use moved enough or enough time passed, merges the measured points a feed supplies,
/// holds at most `capacity` points per account (weekly and Fable combined), starts a fresh series when a
/// window resets or the feed changes, and saves atomically beside
/// `last-feed.json`. Stores only numbers, timestamps and an opaque hash of the feed and Claude organization;
/// no credentials, no feed URL and no organization ID.
@MainActor
final class UsageHistory {
    struct Point: Codable, Equatable {
        /// Seconds since the reference date.
        let at: Double
        let used: Double
    }

    struct Series: Codable, Equatable {
        var source: String
        var resetsAt: Double
        var duration: Double
        var points: [Point]
        /// The latest reading, even between chart samples, so a drop can start a new window after restart.
        var lastUsed: Double?
        /// Earliest valid measurement after a mid-window reset, in seconds since the reference date.
        var resetAfter: Double?
    }

    static let capacity = 240
    /// A move of at least `minMove` points is kept once `minSpacing` seconds have passed since the last point.
    static let minMove = 0.5
    static let minSpacing: TimeInterval = 300
    /// A jump of at least `burstMove` points is kept at once, so quick bursts draw real slopes.
    static let burstMove = 2.0
    /// A point is kept at least this often even when use has not moved.
    static let heartbeat: TimeInterval = 1200
    /// Points closer together than this count as one when series merge.
    static let mergeSpacing: TimeInterval = 60
    /// The most a feed's reset time may wander inside one window.
    nonisolated static let resetJitter: TimeInterval = 300
    /// A fall in use larger than this inside one window means the window was reset.
    private static let resetDrop = 5.0
    private static let maxFileBytes = 2_000_000

    nonisolated static let defaultURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Dockside", isDirectory: true)
        .appendingPathComponent("usage-history.json")

    private(set) var series: [String: Series] = [:]
    /// True while a change is waiting for a write that has not succeeded yet.
    private(set) var savePending = false
    private let file: URL?

    init(file: URL? = UsageHistory.defaultURL) {
        self.file = file
        guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maxFileBytes + 1), data.count <= Self.maxFileBytes,
              let saved = try? JSONDecoder().decode([String: Series].self, from: data) else { return }
        series = saved
        for account in Set(saved.keys.map(Self.account)) { enforceCapacity(account: account) }
    }

    /// An opaque, stable identifier for where readings come from. An account that reads the feed is bound
    /// to its URL, whichever source wins a window; a local-only account has one local identity. The Claude
    /// account is also bound to the selected organization, since its local cache readings follow that choice.
    nonisolated static func sourceID(_ feed: String?, fromFeed: Bool = true, account: String? = nil,
                                     claudeOrganizationID: String? = nil) -> String {
        var origin = fromFeed && feed != nil ? "feed|" + feed! : "local|"
        // A feed URL never holds a newline, so the organization cannot be mistaken for part of it.
        if account == UsageClient.claudeAccount, let claudeOrganizationID { origin += "\norg|" + claudeOrganizationID }
        let digest = SHA256.hash(data: Data(("dockside-history|" + origin).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Weekly and Fable series of one account get distinct fixed-width prefixes, so no account name can
    /// make one series' key equal another's.
    nonisolated static func key(_ account: String, fable: Bool) -> String { (fable ? "f|" : "w|") + account }

    private static func account(_ key: String) -> String { String(key.dropFirst(2)) }

    /// Records one reading. A new window, a new feed or a changed window length starts a fresh series.
    func record(account: String, fable: Bool = false, used: Double, resetsAt: Date, duration: TimeInterval,
                source: String, at now: Date) {
        let key = Self.key(account, fable: fable)
        guard used.isFinite, (0...100).contains(used), duration > 0, resetsAt > now else { return }
        let point = Point(at: now.timeIntervalSinceReferenceDate, used: used)
        let reset = resetsAt.timeIntervalSinceReferenceDate
        let start = reset - duration
        var next = currentSeries(for: key, source: source, reset: reset, duration: duration)
        guard point.at >= max(start, next.resetAfter ?? start),
              next.points.last.map({ point.at >= $0.at }) ?? true else { return }
        if used < (next.lastUsed ?? next.points.last?.used ?? 0) - Self.resetDrop {
            next.points.removeAll()
            next.resetAfter = point.at
        }
        next.lastUsed = used
        next.points.removeAll { $0.at < start }
        if next.points.last?.at == point.at {
            next.points[next.points.count - 1] = point
        } else if Self.shouldKeep(point, after: next.points.last) {
            next.points.append(point)
        }
        store(next, account: account, fable: fable)
    }

    private func currentSeries(for key: String, source: String, reset: Double, duration: Double) -> Series {
        guard var saved = series[key], saved.source == source, saved.duration == duration,
              abs(saved.resetsAt - reset) <= Self.resetJitter else {
            return Series(source: source, resetsAt: reset, duration: duration, points: [])
        }
        saved.resetsAt = reset
        return saved
    }

    private static func shouldKeep(_ point: Point, after last: Point?) -> Bool {
        guard let last else { return true }
        let elapsed = point.at - last.at, moved = abs(point.used - last.used)
        return moved >= burstMove || elapsed >= heartbeat || (moved >= minMove && elapsed >= minSpacing)
    }

    /// Merges feed and saved measurements inside the current window, keeping the latest of nearby points.
    func mergeSeries(account: String, fable: Bool = false, points: [UsageSamplePoint], resetsAt: Date,
                     duration: TimeInterval, source: String, at now: Date) {
        let key = Self.key(account, fable: fable)
        guard duration > 0, resetsAt > now else { return }
        let reset = resetsAt.timeIntervalSinceReferenceDate
        let start = reset - duration, nowSeconds = now.timeIntervalSinceReferenceDate
        var next = currentSeries(for: key, source: source, reset: reset, duration: duration)
        let earliest = max(start, next.resetAfter ?? start)
        let feed = points.compactMap { point -> Point? in
            let at = point.at.timeIntervalSinceReferenceDate
            guard at.isFinite, point.used.isFinite, at >= earliest, at <= nowSeconds else { return nil }
            return Point(at: at, used: min(100, max(0, point.used)))
        }
        guard !feed.isEmpty else { return }
        let local = next.points.filter { $0.at >= earliest && $0.at <= nowSeconds }
        var merged: [Point] = []
        // Sort newest first. Swift's stable sort gives a recorded reading priority at the same timestamp.
        for point in (local + feed).sorted(by: { $0.at > $1.at }) {
            if let newer = merged.last, newer.at - point.at < Self.mergeSpacing { continue }
            merged.append(point)
        }
        next.points = merged.reversed()
        if next.lastUsed == nil { next.lastUsed = next.points.last?.used }
        store(next, account: account, fable: fable)
    }

    private func store(_ next: Series, account: String, fable: Bool) {
        let key = Self.key(account, fable: fable)
        let other = Self.key(account, fable: !fable)
        let before = series[key], beforeOther = series[other]
        series[key] = next
        enforceCapacity(account: account)
        if before != series[key] || beforeOther != series[other] {
            savePending = true
        }
        flush()
    }

    /// Keeps the first and last point and spreads the rest evenly, so a long series fits the limit
    /// without losing the start of the window. Each point fills the largest remaining gap in time.
    private static func thinned(_ points: [Point], to limit: Int) -> [Point] {
        guard points.count > limit, limit >= 2 else { return points }
        let last = points.count - 1
        var kept = [0, last]
        var gaps = [(first: 0, last: last)]
        func span(_ gap: (first: Int, last: Int)) -> Double { points[gap.last].at - points[gap.first].at }
        while kept.count < limit, let widest = gaps.indices.max(by: { span(gaps[$0]) < span(gaps[$1]) }) {
            let gap = gaps.remove(at: widest)
            let midpoint = points[gap.first].at + span(gap) / 2
            var lower = gap.first + 1, upper = gap.last - 1
            while lower < upper {
                let index = (lower + upper) / 2
                if points[index].at < midpoint { lower = index + 1 } else { upper = index }
            }
            let previous = lower - 1
            let nearest = previous > gap.first && midpoint - points[previous].at <= abs(points[lower].at - midpoint)
                ? previous : lower
            kept.append(nearest)
            if nearest - gap.first > 1 { gaps.append((gap.first, nearest)) }
            if gap.last - nearest > 1 { gaps.append((nearest, gap.last)) }
        }
        return kept.sorted().map { points[$0] }
    }

    /// The saved points of the series' current window as (fraction of the window, used 0...1).
    func points(account: String, fable: Bool = false, resetsAt: Date, duration: TimeInterval,
                source: String) -> [(x: Double, y: Double)] {
        guard let saved = series[Self.key(account, fable: fable)], duration > 0, saved.source == source,
              abs(saved.resetsAt - resetsAt.timeIntervalSinceReferenceDate) <= Self.resetJitter else { return [] }
        let start = resetsAt.timeIntervalSinceReferenceDate - duration
        return saved.points.compactMap { point in
            let x = (point.at - start) / duration
            return (0...1).contains(x) ? (x, min(1, max(0, point.used / 100))) : nil
        }
    }

    /// Drops series whose window has ended.
    func prune(now: Date) {
        let before = series.count
        series = series.filter { $0.value.resetsAt > now.timeIntervalSinceReferenceDate }
        if series.count != before { savePending = true }
        flush()
    }

    /// Each series can use half the account's capacity plus whatever the other series leaves free.
    private func enforceCapacity(account: String) {
        let weekly = Self.key(account, fable: false), fable = Self.key(account, fable: true)
        let weeklyCount = series[weekly]?.points.count ?? 0, fableCount = series[fable]?.points.count ?? 0
        let half = Self.capacity / 2
        for (key, count, otherCount) in [(weekly, weeklyCount, fableCount), (fable, fableCount, weeklyCount)] {
            let limit = Self.capacity - min(half, otherCount)
            if count > limit, let points = series[key]?.points {
                series[key]?.points = Self.thinned(points, to: limit)
            }
        }
    }

    private func flush() {
        guard let file else {
            savePending = false
            return
        }
        guard savePending else { return }
        guard let data = try? JSONEncoder().encode(series), data.count <= Self.maxFileBytes else {
            savePending = false
            return
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            savePending = false
        } catch {
            // Stays pending; the next reading retries the write.
        }
    }
}
