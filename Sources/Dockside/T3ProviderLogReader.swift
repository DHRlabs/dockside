import Foundation
import os

/// Reads Claude's rate-limit numbers from T3 Code's own provider logs on this Mac.
/// It opens only regular `events.*.log` files, reads the tail of each, and decodes only the usage numbers of
/// `rate_limit_event` lines from the personal Claude instance. It reads no credentials, settings or secrets.
final class T3ProviderLogReader: @unchecked Sendable {
    struct Window: Equatable, Sendable {
        /// Percent used, 0...100.
        let used: Double
        let resetsAt: Date
        let observedAt: Date
    }

    struct Observation: Equatable, Sendable {
        var fiveHour: Window?
        var sevenDay: Window?
        /// The weekly window that includes overage, shown only in the hover card as Claude Fable.
        var fable: Window?

        var observedAt: Date? { [fiveHour, sevenDay, fable].compactMap { $0?.observedAt }.max() }
        var isEmpty: Bool { fiveHour == nil && sevenDay == nil && fable == nil }
    }

    enum Result: Equatable, Sendable {
        case reading(Observation)
        case unavailable
    }

    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/userdata/logs/provider", isDirectory: true)
    /// Only the personal local Claude instance counts; the Bryten seats run under other instance names.
    static let sessionPrefix = "provider-session:provider-instance:claudeAgent:"
    static let maxFiles = 60
    static let tailBytes = 256 * 1024

    private struct Entry {
        let modified: Date
        let size: Int
        let observation: Observation
    }

    let directory: URL
    private let cache = OSAllocatedUnfairLock(initialState: [String: Entry]())
    private let parsedCount = OSAllocatedUnfairLock(initialState: 0)

    init(directory: URL = T3ProviderLogReader.defaultDirectory) { self.directory = directory }

    /// How many file tails have been decoded so far; an unchanged file is not decoded again.
    var filesParsed: Int { parsedCount.withLock { $0 } }

    func read() -> Result {
        let files = recentLogs()
        guard !files.isEmpty else {
            cache.withLock { $0.removeAll() }
            return .unavailable
        }
        var best = Observation()
        var kept: [String: Entry] = [:]
        for file in files {
            let name = file.url.lastPathComponent
            let known = cache.withLock { $0[name] }
            let entry: Entry
            if let known, known.modified == file.modified, known.size == file.size {
                entry = known
            } else {
                entry = Entry(modified: file.modified, size: file.size,
                              observation: Self.observation(in: file.url, size: file.size))
                parsedCount.withLock { $0 += 1 }
            }
            kept[name] = entry
            Self.merge(entry.observation, into: &best)
        }
        let latest = kept
        cache.withLock { $0 = latest }
        return best.isEmpty ? .unavailable : .reading(best)
    }

    private struct LogFile {
        let url: URL
        let modified: Date
        let size: Int
    }

    private func recentLogs() -> [LogFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        let files = urls.compactMap { url -> LogFile? in
            let name = url.lastPathComponent
            guard name.hasPrefix("events."), name.hasSuffix(".log"),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true, values.isRegularFile == true,
                  let modified = values.contentModificationDate, let size = values.fileSize, size > 0 else { return nil }
            return LogFile(url: url, modified: modified, size: size)
        }
        return Array(files.sorted { $0.modified > $1.modified }.prefix(Self.maxFiles))
    }

    /// The freshest reading of each window in the tail of one log.
    private static func observation(in url: URL, size: Int) -> Observation {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Observation() }
        defer { try? handle.close() }
        let start = max(0, size - tailBytes)
        // One byte before the tail tells a line that starts exactly at the tail from a cut one.
        let from = max(0, start - 1)
        guard (try? handle.seek(toOffset: UInt64(from))) != nil,
              var data = try? handle.read(upToCount: tailBytes + start - from) else { return Observation() }
        // Drop through the first newline: the partial first line, or only that preceding newline.
        if start > 0, let newline = data.firstIndex(of: 0x0A) { data = data.suffix(from: data.index(after: newline)) }
        else if start > 0 { return Observation() }
        var found = Observation()
        let marker = Data("\"rate_limit_event\"".utf8)
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) where line.range(of: marker) != nil {
            guard let parsed = parse(line: Data(line)) else { continue }
            merge(parsed, into: &found)
        }
        return found
    }

    static func parse(line: Data) -> Observation? {
        guard let brace = line.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        let prefix = String(decoding: line[line.startIndex..<brace], as: UTF8.self)
        guard let record = try? JSONDecoder().decode(Record.self, from: line[brace...]),
              record.providerSessionId?.hasPrefix(sessionPrefix) == true,
              record.providerSessionId?.count ?? 0 > sessionPrefix.count,
              record.event?.payload?.type == "rate_limit_event",
              let windows = record.event?.payload?.rateLimitInfo?.unifiedWindows,
              let observedAt = observedTime(written: record.event?.payload?.writtenAt, prefix: prefix) else { return nil }
        func window(_ key: String) -> Window? {
            guard let raw = windows[key]?.value, let fraction = raw.utilization, fraction.isFinite, fraction >= 0,
                  let reset = raw.resetsAt, reset.isFinite, reset > 0 else { return nil }
            return Window(used: (min(100, max(0, fraction * 100)) * 1_000_000).rounded() / 1_000_000,
                          resetsAt: Date(timeIntervalSince1970: reset > 100_000_000_000 ? reset / 1000 : reset),
                          observedAt: observedAt)
        }
        let result = Observation(fiveHour: window("five_hour"), sevenDay: window("seven_day"),
                                 fable: window("seven_day_overage_included"))
        return result.isEmpty ? nil : result
    }

    private static func observedTime(written: String?, prefix: String) -> Date? {
        if let date = UsageDate.parse(written) { return date }
        guard let open = prefix.firstIndex(of: "["), let close = prefix.firstIndex(of: "]"), open < close else { return nil }
        return UsageDate.parse(String(prefix[prefix.index(after: open)..<close]))
    }

    private static func merge(_ next: Observation, into best: inout Observation) {
        func fresher(_ a: Window?, _ b: Window?) -> Window? {
            guard let a else { return b }
            guard let b else { return a }
            return b.observedAt > a.observedAt ? b : a
        }
        best.fiveHour = fresher(best.fiveHour, next.fiveHour)
        best.sevenDay = fresher(best.sevenDay, next.sevenDay)
        best.fable = fresher(best.fable, next.fable)
    }

    // Decodes only the fields a usage reading needs; everything else in the line is ignored.
    private struct Record: Decodable {
        struct Event: Decodable {
            struct Payload: Decodable {
                struct Info: Decodable {
                    let unifiedWindows: [String: Lenient<Raw>]?

                    private enum CodingKeys: String, CodingKey { case unifiedWindows }

                    init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        unifiedWindows = try? container.decodeIfPresent([String: Lenient<Raw>].self, forKey: .unifiedWindows)
                    }
                }

                let type: String?
                let writtenAt: String?
                let rateLimitInfo: Info?

                private enum CodingKeys: String, CodingKey {
                    case type
                    case writtenAt = "written_at"
                    case rateLimitInfo = "rate_limit_info"
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    type = try? container.decodeIfPresent(String.self, forKey: .type)
                    writtenAt = try? container.decodeIfPresent(String.self, forKey: .writtenAt)
                    rateLimitInfo = try? container.decodeIfPresent(Info.self, forKey: .rateLimitInfo)
                }
            }

            let payload: Payload?

            private enum CodingKeys: String, CodingKey { case payload }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                payload = try? container.decodeIfPresent(Payload.self, forKey: .payload)
            }
        }

        struct Raw: Decodable {
            let utilization: Double?
            let resetsAt: Double?

            private enum CodingKeys: String, CodingKey { case utilization, resetsAt }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                utilization = try? container.decodeIfPresent(Double.self, forKey: .utilization)
                resetsAt = try? container.decodeIfPresent(Double.self, forKey: .resetsAt)
            }
        }

        let providerSessionId: String?
        let event: Event?

        private enum CodingKeys: String, CodingKey { case providerSessionId, event }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            providerSessionId = try? container.decodeIfPresent(String.self, forKey: .providerSessionId)
            event = try? container.decodeIfPresent(Event.self, forKey: .event)
        }
    }

    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }
}
