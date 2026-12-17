import Foundation

/// Weekly usage points per account, kept so the AI Usage overlay can draw how the week has gone.
/// Holds at most `capacity` points per series, drops a series when its week resets, and saves
/// atomically beside `last-feed.json`. Stores only numbers and timestamps keyed by the feed's own
/// account key; no credentials and no feed URL.
@MainActor
final class UsageHistory {
    struct Point: Codable, Equatable {
        /// Seconds since the reference date.
        let at: Double
        let used: Double
    }

    struct Series: Codable, Equatable {
        var resetsAt: Double
        var duration: Double
        var points: [Point]
    }

    static let capacity = 200
    /// One saved point per this many seconds; the newest point is refreshed in place between them.
    private static let spacing: TimeInterval = 50 * 60
    private static let maxFileBytes = 2_000_000

    nonisolated static let defaultURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Dockside", isDirectory: true)
        .appendingPathComponent("usage-history.json")

    private(set) var series: [String: Series] = [:]
    private let file: URL?

    init(file: URL? = UsageHistory.defaultURL) {
        self.file = file
        guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maxFileBytes + 1), data.count <= Self.maxFileBytes,
              let saved = try? JSONDecoder().decode([String: Series].self, from: data) else { return }
        series = saved.mapValues { value in
            var value = value
            value.points = Array(value.points.suffix(Self.capacity))
            return value
        }
    }

    /// Records one reading. A different reset time starts a fresh week.
    func record(key: String, used: Double, resetsAt: Date, duration: TimeInterval, at now: Date) {
        guard used.isFinite, (0...100).contains(used), duration > 0, resetsAt > now else { return }
        let point = Point(at: now.timeIntervalSinceReferenceDate, used: used)
        let reset = resetsAt.timeIntervalSinceReferenceDate
        var current = series[key]
        var changed = false
        if let existing = current, abs(existing.resetsAt - reset) > 3600 || existing.duration != duration {
            current = nil
            changed = true
        }
        var next = current ?? Series(resetsAt: reset, duration: duration, points: [])
        next.resetsAt = reset
        let weekStart = reset - duration
        next.points.removeAll { $0.at < weekStart || $0.at > point.at }
        if let last = next.points.last, point.at - last.at < Self.spacing {
            next.points[next.points.count - 1] = point
        } else {
            next.points.append(point)
            changed = true
        }
        if next.points.count > Self.capacity { next.points.removeFirst(next.points.count - Self.capacity) }
        series[key] = next
        if changed { save() }
    }

    /// The saved points of the series' current week as (fraction of the week, used 0...1).
    func points(key: String, resetsAt: Date, duration: TimeInterval) -> [(x: Double, y: Double)] {
        guard let saved = series[key], duration > 0, abs(saved.resetsAt - resetsAt.timeIntervalSinceReferenceDate) <= 3600
        else { return [] }
        let start = resetsAt.timeIntervalSinceReferenceDate - duration
        return saved.points.compactMap { point in
            let x = (point.at - start) / duration
            return (0...1).contains(x) ? (x, min(1, max(0, point.used / 100))) : nil
        }
    }

    /// Drops series whose week ended long ago.
    func prune(now: Date) {
        let before = series.count
        series = series.filter { $0.value.resetsAt > now.timeIntervalSinceReferenceDate - 86400 }
        if series.count != before { save() }
    }

    private func save() {
        guard let file, let data = try? JSONEncoder().encode(series), data.count <= Self.maxFileBytes else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
