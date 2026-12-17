import CryptoKit
import Foundation

/// Usage points per account window, kept so the AI Usage overlay can draw how the week has gone.
/// Samples once per `spacing`, holds at most `capacity` points per account (weekly and Fable combined),
/// starts a fresh series when a window resets or the feed changes, and saves atomically beside
/// `last-feed.json`. Stores only numbers, timestamps and an opaque hash of the feed; no credentials
/// and no feed URL.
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
    }

    static let capacity = 200
    /// One saved point per this many seconds.
    static let spacing: TimeInterval = 50 * 60
    /// The most a feed's reset time may wander inside one window.
    static let resetJitter: TimeInterval = 300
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

    /// An opaque, stable identifier for where readings come from. Readings that came from the feed are
    /// bound to its URL; readings from this Mac's own pollers share one local identity, so switching an
    /// account between its local cache and the feed never mixes their points.
    nonisolated static func sourceID(_ feed: String?, fromFeed: Bool = true) -> String {
        let origin = fromFeed && feed != nil ? "feed|" + feed! : "local|"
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
        var next = series[key] ?? Series(source: source, resetsAt: reset, duration: duration, points: [])
        var changed = series[key] == nil
        if series[key] != nil,
           next.source != source || next.duration != duration || abs(next.resetsAt - reset) > Self.resetJitter
            || used < (next.lastUsed ?? next.points.last?.used ?? 0) - Self.resetDrop {
            next = Series(source: source, resetsAt: reset, duration: duration, points: [])
            changed = true
        }
        next.resetsAt = reset
        if next.lastUsed != used { changed = true }
        next.lastUsed = used
        let weekStart = reset - duration
        next.points.removeAll { $0.at < weekStart || $0.at > point.at }
        if next.points.last.map({ point.at - $0.at >= Self.spacing }) ?? true {
            next.points.append(point)
            changed = true
        }
        series[key] = next
        if changed {
            enforceCapacity(account: Self.account(key))
            savePending = true
        }
        flush()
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

    /// Weekly and Fable points of one account share the capacity; the oldest points go first.
    private func enforceCapacity(account: String) {
        let keys = [Self.key(account, fable: false), Self.key(account, fable: true)]
        func total() -> Int { keys.reduce(0) { $0 + (series[$1]?.points.count ?? 0) } }
        while total() > Self.capacity {
            let oldest = keys.compactMap { key in series[key]?.points.first.map { (key, $0.at) } }
                .min { $0.1 < $1.1 }
            guard let key = oldest?.0 else { return }
            series[key]?.points.removeFirst()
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
