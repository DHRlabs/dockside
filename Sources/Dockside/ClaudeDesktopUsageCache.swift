import Foundation
import Darwin
import os

struct ClaudeResponse: Decodable, Sendable {
    let fiveHour: ClaudeWindow?
    let sevenDay: ClaudeWindow?
    let fable: ClaudeWindow?
    /// The same payload also carries a `limits` array with per-model weekly entries.
    let limits: [ClaudeLimit]?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case fable
        case overageIncluded = "seven_day_overage_included"
        case limits
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try container.decodeIfPresent(ClaudeWindow.self, forKey: .fiveHour)
        sevenDay = try container.decodeIfPresent(ClaudeWindow.self, forKey: .sevenDay)
        fable = (try? container.decodeIfPresent(ClaudeWindow.self, forKey: .fable))
            ?? (try? container.decodeIfPresent(ClaudeWindow.self, forKey: .overageIncluded))
        // An odd limits array never keeps the five-hour and weekly numbers from decoding.
        limits = try? container.decodeIfPresent([ClaudeLimit].self, forKey: .limits)
    }
}

/// One entry of the payload's `limits` array, such as the weekly limit scoped to a single model.
struct ClaudeLimit: Decodable, Sendable {
    struct Scope: Decodable, Sendable {
        struct Model: Decodable, Sendable {
            let displayName: String?

            enum CodingKeys: String, CodingKey {
                case displayName = "display_name"
            }
        }

        let model: Model?
    }

    let kind: String?
    let percent: Double?
    let resetsAt: String?
    let scope: Scope?

    enum CodingKeys: String, CodingKey {
        case kind, percent, scope
        case resetsAt = "resets_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try? container.decodeIfPresent(String.self, forKey: .kind)
        percent = try? container.decodeIfPresent(Double.self, forKey: .percent)
        resetsAt = try? container.decodeIfPresent(String.self, forKey: .resetsAt)
        scope = try? container.decodeIfPresent(Scope.self, forKey: .scope)
    }
}

struct ClaudeWindow: Decodable, Sendable {
    let utilization: Double
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }
}

struct ClaudeDesktopUsageCache: Sendable {
    struct Reading: Sendable {
        let response: ClaudeResponse
        let savedAt: Date
        let savedAtSpec: (seconds: Int, nanoseconds: Int)
    }

    struct Scan: Sendable {
        let reading: Reading?
        let filesScanned: Int
    }

    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/Cache/Cache_Data",
                                isDirectory: true)

    static let headerBytes = 24
    static let maxEntryBytes = 512 * 1024
    static let maxKeyBytes = 8 * 1024
    static let maxDecompressedBytes = 256 * 1024

    private static let entryMagic: UInt64 = 0xfcfb_6d1b_a772_5c30
    private static let eofMagic: UInt64 = 0xf4fa_6f45_970d_41d8
    private static let zstdMagic: [UInt8] = [0x28, 0xb5, 0x2f, 0xfd]
    private static let eofBytes = 24
    private static let keySHA256Bytes = 32
    private static let modificationDateTolerance: TimeInterval = 1
    /// A directory whose modification date has not moved is re-enumerated at most this often, as a safety net.
    private static let reconcileInterval: TimeInterval = 300
    /// File systems stamp directories coarsely; a date this much older than a scan cannot hide a later change.
    private static let settleInterval: TimeInterval = 2

    private enum Entry {
        case other
        case usage(Reading?)
    }

    private struct ScanState {
        var knownEntries: Set<URL> = []
        var lastScanStarted: Date?
        /// The directory's modification date when it was last enumerated in full.
        var lastDirectoryModified: Date?
        var lastSavedAtSpec: (seconds: Int, nanoseconds: Int)?
    }

    let directory: URL
    let organizationID: String?
    private let scanState = OSAllocatedUnfairLock(initialState: ScanState())

    init(directory: URL = ClaudeDesktopUsageCache.defaultDirectory, organizationID: String? = nil) {
        self.directory = directory
        let trimmed = organizationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.organizationID = trimmed?.isEmpty == true ? nil : trimmed
    }

    func read(now: () -> Date = Date.init) -> Scan {
        scanState.withLock { state in
            let scanStarted = now()
            var freshest: (url: URL, reading: Reading)?
            var filesScanned = 0

            func inspect(_ url: URL) {
                filesScanned += 1
                switch entry(at: url) {
                case .other:
                    state.knownEntries.remove(url)
                case .usage(let reading):
                    state.knownEntries.insert(url)
                    guard let reading else { return }
                    if let current = freshest {
                        let isNewer = reading.savedAtSpec > current.reading.savedAtSpec
                        let winsTie = reading.savedAtSpec == current.reading.savedAtSpec
                            && url.lastPathComponent < current.url.lastPathComponent
                        guard isNewer || winsTie else { return }
                    }
                    freshest = (url, reading)
                }
            }

            let inspectedKnownURLs = state.knownEntries
            for url in inspectedKnownURLs { inspect(url) }

            // If the latest remembered reading disappeared or regressed, older files can win again.
            // Start the overlap at the previous enumeration's start to cover concurrent cache writes.
            let regressed = state.lastSavedAtSpec.map { previous in
                freshest.map { $0.reading.savedAtSpec < previous } ?? true
            } ?? false
            var modifiedSince: Date?
            if let lastScanStarted = state.lastScanStarted, scanStarted >= lastScanStarted, !regressed {
                modifiedSince = lastScanStarted.addingTimeInterval(-2)
            }
            // New cache files change the directory's modification date; the known entries above already
            // cover files rewritten in place. Skip the full listing while the date holds still.
            var directoryInfo = stat()
            let directoryModified = stat(directory.path, &directoryInfo) == 0
                ? Date(timeIntervalSince1970: Double(directoryInfo.st_mtimespec.tv_sec)
                       + Double(directoryInfo.st_mtimespec.tv_nsec) / 1e9)
                : nil
            if !regressed, let directoryModified, directoryModified == state.lastDirectoryModified,
               let lastScanStarted = state.lastScanStarted, scanStarted >= lastScanStarted,
               scanStarted.timeIntervalSince(lastScanStarted) < Self.reconcileInterval {
                return Scan(reading: freshest?.reading, filesScanned: filesScanned)
            }
            // Directory dates are approximate. Rank decoded entries by the descriptor's exact mtime.
            let candidateCutoff = freshest?.reading.savedAt.addingTimeInterval(-Self.modificationDateTolerance)
            if let entries = recentEntries(modifiedSince: modifiedSince, candidateCutoff: candidateCutoff,
                                           excluding: inspectedKnownURLs) {
                for (url, modified) in entries {
                    if let freshest,
                       modified < freshest.reading.savedAt.addingTimeInterval(-Self.modificationDateTolerance) {
                        break
                    }
                    inspect(url)
                }
                state.lastScanStarted = scanStarted
                // Only a date well before this scan can vouch that nothing was added after it.
                state.lastDirectoryModified = directoryModified.flatMap {
                    scanStarted.timeIntervalSince($0) >= Self.settleInterval ? $0 : nil
                }
                state.lastSavedAtSpec = freshest?.reading.savedAtSpec
            }
            return Scan(reading: freshest?.reading, filesScanned: filesScanned)
        }
    }

    private func recentEntries(modifiedSince: Date?, candidateCutoff: Date?,
                               excluding inspectedKnownURLs: Set<URL>) -> [(URL, Date)]? {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return nil }

        return files.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasSuffix("_0"),
                  !inspectedKnownURLs.contains(url),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > Self.headerBytes, size <= Self.maxEntryBytes,
                  let modified = values.contentModificationDate,
                  modifiedSince.map({ modified >= $0 }) ?? true,
                  candidateCutoff.map({ modified >= $0 }) ?? true
            else { return nil }
            return (url, modified)
        }
        .sorted { $0.1 > $1.1 }
    }

    private func entry(at url: URL) -> Entry {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return .other }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var originalInfo = stat()
        guard fstat(descriptor, &originalInfo) == 0,
              originalInfo.st_mode & S_IFMT == S_IFREG,
              originalInfo.st_size >= off_t(Self.headerBytes),
              originalInfo.st_size <= off_t(Self.maxEntryBytes)
        else { return .other }

        // Read exactly the fixed header and its declared key; a short key must
        // never make this prefix read spill into an unrelated response body.
        guard let headerData = try? handle.read(upToCount: Self.headerBytes),
              headerData.count == Self.headerBytes,
              let keyLength = Self.keyLength(in: [UInt8](headerData)),
              let keyData = try? handle.read(upToCount: keyLength),
              keyData.count == keyLength,
              let key = String(bytes: keyData, encoding: .utf8),
              Self.isUsageEndpoint(key, organizationID: organizationID)
        else { return .other }

        return .usage(reading(from: handle, originalInfo: originalInfo, keyLength: keyLength))
    }

    private func reading(from handle: FileHandle, originalInfo: stat, keyLength: Int) -> Reading? {
        let bodyStart = Self.headerBytes + keyLength
        do {
            try handle.seek(toOffset: UInt64(originalInfo.st_size - off_t(Self.eofBytes)))
        } catch {
            return nil
        }
        guard let eofData = try? handle.read(upToCount: Self.eofBytes),
              eofData.count == Self.eofBytes
        else { return nil }

        let eof = [UInt8](eofData)
        let flags = Self.readUInt32(eof, at: 8)
        let headerStreamSize = Int(Self.readUInt32(eof, at: 16))
        let hashSize = flags & 2 == 0 ? 0 : Self.keySHA256Bytes
        let bodyLength = Int(originalInfo.st_size) - bodyStart - 2 * Self.eofBytes
            - headerStreamSize - hashSize
        guard Self.readUInt64(eof, at: 0) == Self.eofMagic,
              flags & ~UInt32(3) == 0,
              Self.readUInt32(eof, at: 20) == 0
        else { return nil }
        let response: ClaudeResponse
        do {
            guard bodyLength > Self.zstdMagic.count,
                  bodyLength <= Self.maxEntryBytes,
                  (try? handle.seek(toOffset: UInt64(bodyStart + bodyLength))) != nil,
                  let bodyEOFData = try? handle.read(upToCount: Self.eofBytes),
                  bodyEOFData.count == Self.eofBytes
            else { return nil }

            let bodyEOF = [UInt8](bodyEOFData)
            let bodyFlags = Self.readUInt32(bodyEOF, at: 8)
            guard Self.readUInt64(bodyEOF, at: 0) == Self.eofMagic,
                  bodyFlags & ~UInt32(3) == 0,
                  Self.readUInt32(bodyEOF, at: 20) == 0,
                  (try? handle.seek(toOffset: UInt64(bodyStart))) != nil,
                  let data = try? handle.read(upToCount: bodyLength),
                  data.count == bodyLength
            else { return nil }

            let bytes = [UInt8](data)
            guard bodyFlags & 1 == 0 || Self.ieeeCRC32(bytes) == Self.readUInt32(bodyEOF, at: 12),
                  Array(bytes[..<Self.zstdMagic.count]) == Self.zstdMagic,
                  let body = ZstdDecoder.decompress(bytes),
                  let decoded = try? JSONDecoder().decode(ClaudeResponse.self, from: body)
            else { return nil }
            response = decoded
        }

        guard [response.fiveHour, response.sevenDay].contains(where: { window in
            guard let window, (0...100).contains(window.utilization) else { return false }
            return UsageDate.parse(window.resetsAt) != nil
        }) else { return nil }

        var finalInfo = stat()
        guard fstat(handle.fileDescriptor, &finalInfo) == 0,
              finalInfo.st_size == originalInfo.st_size,
              finalInfo.st_mtimespec.tv_sec == originalInfo.st_mtimespec.tv_sec,
              finalInfo.st_mtimespec.tv_nsec == originalInfo.st_mtimespec.tv_nsec,
              finalInfo.st_ctimespec.tv_sec == originalInfo.st_ctimespec.tv_sec,
              finalInfo.st_ctimespec.tv_nsec == originalInfo.st_ctimespec.tv_nsec
        else { return nil }
        let savedAt = Date(timeIntervalSince1970:
            TimeInterval(originalInfo.st_mtimespec.tv_sec)
            + TimeInterval(originalInfo.st_mtimespec.tv_nsec) / 1_000_000_000)
        return Reading(response: response, savedAt: savedAt,
                       savedAtSpec: (originalInfo.st_mtimespec.tv_sec, originalInfo.st_mtimespec.tv_nsec))
    }

    private static func isUsageEndpoint(_ key: String, organizationID: String? = nil) -> Bool {
        let prefix = "1/0/https://claude.ai/api/organizations/"
        guard key.hasPrefix(prefix) else { return false }
        let suffix = key.dropFirst(prefix.count)
        let path = suffix.prefix { $0 != "?" && $0 != "#" }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        let remainder = suffix.dropFirst(path.count)
        guard components.count == 2, !components[0].isEmpty, components[1] == "usage",
              remainder.isEmpty || remainder.first == "?" else { return false }
        guard let organizationID else { return true }
        return components[0].caseInsensitiveCompare(organizationID) == .orderedSame
    }

    private static func keyLength(in header: [UInt8]) -> Int? {
        guard header.count == headerBytes, readUInt64(header, at: 0) == entryMagic else { return nil }
        let length = Int(readUInt32(header, at: 12))
        return length > 0 && length <= maxKeyBytes ? length : nil
    }

    private static func ieeeCRC32(_ bytes: [UInt8]) -> UInt32 {
        var crc = UInt32.max
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = crc & 1 == 0 ? crc >> 1 : (crc >> 1) ^ 0xedb8_8320
            }
        }
        return ~crc
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in (0..<4).reversed() { value = value << 8 | UInt32(bytes[offset + index]) }
        return value
    }

    private static func readUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0..<8).reversed() { value = value << 8 | UInt64(bytes[offset + index]) }
        return value
    }
}

private enum ZstdDecoder {
    private typealias FindFrameSize = @convention(c) (UnsafeRawPointer?, Int) -> Int
    private typealias GetFrameContentSize = @convention(c) (UnsafeRawPointer?, Int) -> UInt64
    private typealias Decompress = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeRawPointer?, Int) -> Int
    private typealias IsError = @convention(c) (Int) -> UInt32

    private struct Functions: @unchecked Sendable {
        let library: UnsafeMutableRawPointer
        let findFrameSize: FindFrameSize
        let getFrameContentSize: GetFrameContentSize
        let decompress: Decompress
        let isError: IsError
    }

    // ponytail: use an already-installed zstd dylib; bundle a decoder if Dockside must run without it.
    private static let functions = loadFunctions()

    static func decompress(_ frame: [UInt8]) -> Data? {
        guard let functions, !frame.isEmpty else { return nil }
        return frame.withUnsafeBytes { source -> Data? in
            guard let pointer = source.baseAddress else { return nil }
            let frameSize = functions.findFrameSize(pointer, source.count)
            guard functions.isError(frameSize) == 0, frameSize > 0,
                  frameSize == source.count
            else { return nil }

            let declaredSize = functions.getFrameContentSize(pointer, frameSize)
            if declaredSize != UInt64.max, declaredSize != UInt64.max - 1,
               declaredSize > UInt64(ClaudeDesktopUsageCache.maxDecompressedBytes) {
                return nil
            }

            var output = [UInt8](repeating: 0, count: ClaudeDesktopUsageCache.maxDecompressedBytes)
            let written = output.withUnsafeMutableBytes { destination in
                functions.decompress(destination.baseAddress, destination.count, pointer, frameSize)
            }
            guard functions.isError(written) == 0, written > 0, written <= output.count else { return nil }
            return Data(output.prefix(written))
        }
    }

    private static func loadFunctions() -> Functions? {
        // Codenotch vendors a decoder because macOS has no system zstd library.
        // This reader reuses the one already installed on this Mac instead.
        let paths = [
            "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib",
            "/opt/homebrew/lib/libzstd.1.dylib",
            "/usr/local/opt/zstd/lib/libzstd.1.dylib",
            "/usr/local/lib/libzstd.1.dylib"
        ]
        for path in paths {
            guard let library = path.withCString({ dlopen($0, RTLD_NOW | RTLD_LOCAL) }) else { continue }
            func symbol<T>(_ name: String, as type: T.Type) -> T? {
                guard let address = name.withCString({ dlsym(library, $0) }) else { return nil }
                return unsafeBitCast(address, to: type)
            }
            guard let findFrameSize = symbol("ZSTD_findFrameCompressedSize", as: FindFrameSize.self),
                  let getFrameContentSize = symbol("ZSTD_getFrameContentSize", as: GetFrameContentSize.self),
                  let decompress = symbol("ZSTD_decompress", as: Decompress.self),
                  let isError = symbol("ZSTD_isError", as: IsError.self)
            else {
                dlclose(library)
                continue
            }
            return Functions(library: library, findFrameSize: findFrameSize,
                             getFrameContentSize: getFrameContentSize,
                             decompress: decompress, isError: isError)
        }
        return nil
    }
}
