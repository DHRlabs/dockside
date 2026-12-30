import Darwin
import Foundation
import IOKit

/// Bounded, timestamped samples for charts that only show the last minute.
struct MinuteSamples<Value> {
    struct Sample {
        let at: Date
        let value: Value
    }

    private var storage: [Sample?]
    private var next = 0
    private var count = 0

    init(capacity: Int = 32) {
        storage = Array(repeating: nil, count: capacity)
    }

    var last: Sample? { count == 0 ? nil : storage[(next + storage.count - 1) % storage.count] }

    func sample(at date: Date) -> Sample? {
        let start = (next + storage.count - count) % storage.count
        for offset in 0..<count {
            if let entry = storage[(start + offset) % storage.count], entry.at == date { return entry }
        }
        return nil
    }

    func nextSample(after date: Date) -> Sample? {
        let start = (next + storage.count - count) % storage.count
        for offset in 0..<count {
            if let entry = storage[(start + offset) % storage.count], entry.at > date { return entry }
        }
        return nil
    }

    func previousSample(before date: Date) -> Sample? {
        let start = (next + storage.count - count) % storage.count
        var prior: Sample?
        for offset in 0..<count {
            guard let entry = storage[(start + offset) % storage.count] else { continue }
            if entry.at >= date { break }
            prior = entry
        }
        return prior
    }

    /// False when the sample is not newer than the last one and did not replace it.
    @discardableResult
    mutating func append(_ value: Value, at date: Date, replacingLast: Bool = true) -> Bool {
        if let last, date <= last.at {
            guard date == last.at, replacingLast else { return false }
            storage[(next + storage.count - 1) % storage.count] = Sample(at: date, value: value)
            return true
        }
        storage[next] = Sample(at: date, value: value)
        next = (next + 1) % storage.count
        count = min(count + 1, storage.count)
        return true
    }

    /// Inserts a sample at its chronological position. Returns false if an entry already sits at `date`
    /// (unless `replacingEqual` accepts that entry) or if `date` is older than the oldest retained sample in a full buffer.
    @discardableResult
    mutating func insert(_ value: Value, at date: Date, replacingEqual: (Value) -> Bool = { _ in false }) -> Bool {
        if count == 0 || date > last!.at {
            return append(value, at: date, replacingLast: false)
        }
        let capacity = storage.count
        let start = (next + capacity - count) % capacity
        var pos = count
        while pos > 0 {
            let entry = storage[(start + pos - 1) % capacity]!
            if entry.at == date {
                guard replacingEqual(entry.value) else { return false }
                storage[(start + pos - 1) % capacity] = Sample(at: date, value: value)
                return true
            }
            if entry.at < date { break }
            pos -= 1
        }
        if pos == 0 && count == capacity { return false }
        if count < capacity {
            var index = count
            while index > pos {
                storage[(start + index) % capacity] = storage[(start + index - 1) % capacity]
                index -= 1
            }
            storage[(start + pos) % capacity] = Sample(at: date, value: value)
            next = (next + 1) % capacity
            count += 1
        } else {
            for index in 0..<(pos - 1) {
                storage[(start + index) % capacity] = storage[(start + index + 1) % capacity]
            }
            storage[(start + pos - 1) % capacity] = Sample(at: date, value: value)
        }
        return true
    }

    mutating func removeLast() {
        guard count > 0 else { return }
        next = (next + storage.count - 1) % storage.count
        storage[next] = nil
        count -= 1
    }

    func samples(at now: Date, window: TimeInterval = 60) -> [Sample] {
        let start = (next + storage.count - count) % storage.count
        return (0..<count).compactMap { offset in
            guard let sample = storage[(start + offset) % storage.count],
                  (0...window).contains(now.timeIntervalSince(sample.at)) else { return nil }
            return sample
        }
    }

    mutating func removeAll() {
        storage = Array(repeating: nil, count: storage.count)
        next = 0
        count = 0
    }
}

public struct SystemStatsReading: Sendable {
    public var cpuPercent: Double?
    public var gpuPercent: Double?
    public var memoryPercent: Double?
    public var temperatureCelsius: Double?
    // The app that used the most GPU time since the last sample, with its share of the GPU.
    public var topGPUApp: (name: String, percent: Double)?
    // The apps using the most GPU time since the last sample, largest first.
    public var topGPUApps: [(name: String, percent: Double)]
    public var physicalMemoryBytes: UInt64
    public var compressedBytes: UInt64?
    public var swapUsedBytes: UInt64?
    public var swapWriteBytesPerSec: Double?
    public var swapReadBytesPerSec: Double?
    public var memoryPressureLevel: MemoryPressureLevel
    public var sampledAt: Date

    public init(
        cpuPercent: Double? = nil,
        gpuPercent: Double? = nil,
        memoryPercent: Double? = nil,
        temperatureCelsius: Double? = nil,
        topGPUApp: (name: String, percent: Double)? = nil,
        topGPUApps: [(name: String, percent: Double)] = [],
        swapUsedBytes: UInt64? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        compressedBytes: UInt64? = nil,
        swapWriteBytesPerSec: Double? = nil,
        swapReadBytesPerSec: Double? = nil,
        memoryPressureLevel: MemoryPressureLevel = .unknown,
        sampledAt: Date = Date()
    ) {
        self.cpuPercent = Self.percentage(cpuPercent)
        self.gpuPercent = Self.percentage(gpuPercent)
        self.memoryPercent = Self.percentage(memoryPercent)
        self.temperatureCelsius = temperatureCelsius.flatMap { SystemStatsTemperature.isValid($0) ? $0 : nil }
        self.topGPUApp = topGPUApp
        self.topGPUApps = topGPUApps.isEmpty ? (topGPUApp.map { [$0] } ?? []) : topGPUApps
        self.physicalMemoryBytes = physicalMemoryBytes
        self.compressedBytes = compressedBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapWriteBytesPerSec = swapWriteBytesPerSec
        self.swapReadBytesPerSec = swapReadBytesPerSec
        self.memoryPressureLevel = memoryPressureLevel
        self.sampledAt = sampledAt
    }

    private static func percentage(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(100, max(0, value))
    }
}

public enum MemoryPressureLevel: String, Sendable {
    case normal, warning, critical, unknown

    init(kernelValue: Int32) {
        switch kernelValue {
        case 1: self = .normal
        case 2: self = .warning
        case 4: self = .critical
        default: self = .unknown
        }
    }

    static func read() -> Self {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size else { return .unknown }
        return Self(kernelValue: value)
    }
}

enum TemperatureUnit: String, CaseIterable {
    case system, fahrenheit, celsius

    static let preferenceKey = "DocksideTemperatureUnit"

    func resolved(for locale: Locale = .current) -> Self {
        guard self == .system else { return self }
        return UnitTemperature(forLocale: locale) == .fahrenheit ? .fahrenheit : .celsius
    }

    var menuTitle: String { self == .system ? "System" : suffix }
    var suffix: String { resolved() == .fahrenheit ? "°F" : "°C" }
    var spokenUnit: String { resolved() == .fahrenheit ? "degrees Fahrenheit" : "degrees Celsius" }

    func displayDegrees(_ celsius: Double) -> Double {
        resolved() == .fahrenheit ? celsius * 9 / 5 + 32 : celsius
    }

    /// A fixed scale point such as the 120°C end of the chart axis, which is not a sensor reading.
    func label(_ celsius: Double) -> String {
        let degrees = displayDegrees(celsius)
        return "\(degrees.isFinite ? Int(min(10_000, max(-10_000, degrees)).rounded()) : 0)" + suffix
    }

    func formatted(_ celsius: Double?) -> String {
        guard let celsius, SystemStatsTemperature.isValid(celsius) else { return "--" + suffix }
        return "\(Int(displayDegrees(celsius).rounded()))" + suffix
    }
}

struct VMSample {
    let stats: vm_statistics64_data_t
    let at: TimeInterval

    func rates(since previous: Self?, pageSize: UInt64)
        -> (written: Double, read: Double)? {
        guard let previous else { return nil }
        let elapsed = at - previous.at
        guard elapsed > 0, elapsed <= 30, pageSize > 0,
              stats.swapouts >= previous.stats.swapouts, stats.swapins >= previous.stats.swapins else { return nil }
        let scale = Double(pageSize) / elapsed
        return (Double(stats.swapouts - previous.stats.swapouts) * scale,
                Double(stats.swapins - previous.stats.swapins) * scale)
    }

    func usedBytes(pageSize: UInt64, physicalMemory: UInt64) -> UInt64 {
        let pages = Int64(stats.active_count) + Int64(stats.inactive_count) + Int64(stats.speculative_count)
            + Int64(stats.wire_count) + Int64(stats.compressor_page_count)
            - Int64(stats.purgeable_count) - Int64(stats.external_page_count)
        return min(physicalMemory, UInt64(max(0, pages)) * pageSize)
    }
}

enum MemoryTankStage: String, CaseIterable {
    case roomy, packing, full, spilling, flooded

    var label: String { rawValue.uppercased() }
}

struct MemoryGauge {
    let reading: SystemStatsReading?
    var sustainedThrashCount = 0

    var percent: Double? { reading?.memoryPercent }
    var physical: UInt64 { reading?.physicalMemoryBytes ?? 0 }
    var swap: UInt64 { reading?.swapUsedBytes ?? 0 }
    var compressed: UInt64 { reading?.compressedBytes ?? 0 }
    var usedFraction: Double { min(1, max(0, (percent ?? 0) / 100)) }
    var compressedFraction: Double { physical > 0 ? min(1, Double(compressed) / Double(physical)) : 0 }

    private var writes: Double? { Self.validRate(reading?.swapWriteBytesPerSec) }
    private var reads: Double { Self.validRate(reading?.swapReadBytesPerSec) ?? 0 }
    private var pressure: MemoryPressureLevel { reading?.memoryPressureLevel ?? .unknown }
    private var underPressure: Bool { pressure == .warning || pressure == .critical }
    var isWriting: Bool { (writes ?? 0) > 0 }

    var isThrashingSample: Bool {
        (writes ?? 0) >= 5_000_000 && reads >= 5_000_000 && underPressure
    }

    var stage: MemoryTankStage? {
        if (writes ?? 0) > 40_000_000 || (pressure == .critical && isWriting) || reads > 30_000_000
            || (isThrashingSample && sustainedThrashCount >= 3) { return .flooded }
        if isWriting || (reads >= 500_000 && underPressure) { return .spilling }
        guard writes == 0, pressure != .unknown || reading?.swapUsedBytes != nil else { return nil }
        let atCapacity = (percent ?? 0) >= 85
        if underPressure || (atCapacity && (swap > 0 || pressure == .unknown)) { return .full }
        guard pressure == .normal, percent != nil else { return nil }
        if compressedFraction >= 0.20 || (atCapacity && reading?.swapUsedBytes == 0) { return .packing }
        return atCapacity ? nil : .roomy
    }

    var stageLabel: String { stage?.label ?? "RAM" }
    var parkedCaption: String? { stage == .full && swap > 0 ? Self.shortGB(swap) : nil }

    var ssdCaption: String {
        if let writes, writes > 0 { return Self.compactRate(writes) }
        if stage == .spilling || stage == .flooded { return "R " + Self.compactRate(reads) }
        guard stage != nil, writes == 0 else { return "--" }
        return parkedCaption.map { "IDLE · " + $0 } ?? "IDLE"
    }

    var ssdFraction: Double {
        let parked = physical > 0 ? sqrt(Double(swap) / Double(physical)) : 0
        return min(1, max(isWriting ? 0.25 : 0, parked))
    }

    private static func validRate(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    private static func compactRate(_ bytesPerSecond: Double) -> String {
        let rate = bytesPerSecond / 1_000_000
        return rate < 1 ? "<1M/s" : String(format: "%.0fM/s", rate)
    }

    static func shortGB(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_073_741_824
        return String(format: value < 9.95 ? "%.1fG" : "%.0fG", value)
            .replacingOccurrences(of: ".0G", with: "G")
    }
}

@MainActor
public final class SystemStatsPoller {
    private let onUpdate: (SystemStatsReading) -> Void
    private let queue = DispatchQueue(label: "Dockside.system-stats")
    private let sampler = SystemStatsSampler()
    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var pressureSource: DispatchSourceMemoryPressure?

    public init(onUpdate: @escaping (SystemStatsReading) -> Void) {
        self.onUpdate = onUpdate
    }

    public func start() {
        guard timer == nil else { return }
        generation &+= 1
        let activeGeneration = generation
        let sample: @Sendable () -> Void = { [weak self, sampler] in
            let reading = sampler.sample()
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.onUpdate(reading)
            }
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        pressure.setEventHandler { [weak pressure, sampler] in
            guard let flags = pressure?.data else { return }
            if flags.contains(.critical) { sampler.pressure = .critical }
            else if flags.contains(.warning) { sampler.pressure = .warning }
            else if flags.contains(.normal) { sampler.pressure = .normal }
        }
        pressureSource = pressure
        pressure.resume()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.setEventHandler(handler: sample)
        timer = source
        queue.async(execute: sample)
        source.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(100))
        source.resume()
    }

    public func stop() {
        generation &+= 1
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        pressureSource?.setEventHandler {}
        pressureSource?.cancel()
        pressureSource = nil
    }
}

private struct CPUCounters {
    let states: [UInt32]
    let at: TimeInterval
}

// The apps using the most CPU and the most memory right now, read on demand (only when someone hovers a
// meter). Processes are grouped by the app they belong to, so a browser's or Claude's helpers count as that
// app. CPU is the Activity Monitor percent, where 100% is one full core. Memory is each process's footprint,
// the Activity Monitor Memory number, which includes memory macOS has compressed or swapped out; processes
// of other users that macOS will not report are left out.
public enum TopProcesses {
    private struct Cache<Value> {
        var value: Value?
        var completedAt: TimeInterval = -.infinity

        mutating func read(_ sample: () -> Value?) -> Value? {
            if ProcessInfo.processInfo.systemUptime - completedAt >= 2 {
                value = sample()
                completedAt = ProcessInfo.processInfo.systemUptime
            }
            return value
        }
    }

    // Each metric reads on its own serial queue, so a stuck CPU read never holds up a RAM read. Hovers that
    // arrive while a read runs wait for it and share its result instead of starting their own.
    private static let cpuQueue = DispatchQueue(label: "Dockside.top-processes.cpu")
    private static let memoryQueue = DispatchQueue(label: "Dockside.top-processes.memory")
    private static var cpuCache = Cache<[(name: String, percent: Double)]>()
    private static var memoryCache = Cache<[(name: String, bytes: UInt64)]>()
    private static let kept = 8

    static func topCPU() -> (name: String, percent: Double)? {
        topCPUApps(limit: 1)?.first
    }

    static func topMemory() -> (name: String, bytes: UInt64)? {
        topMemoryApps(limit: 1)?.first
    }

    /// The apps using the most CPU, largest first.
    static func topCPUApps(limit: Int) -> [(name: String, percent: Double)]? {
        cpuQueue.sync { cpuCache.read(readCPU) }.map { Array($0.prefix(limit)) }
    }

    /// The apps with the largest memory footprint, largest first.
    static func topMemoryApps(limit: Int) -> [(name: String, bytes: UInt64)]? {
        memoryQueue.sync { memoryCache.read(readMemory) }.map { Array($0.prefix(limit)) }
    }

    private static func readCPU() -> [(name: String, percent: Double)]? {
        guard let data = Subprocess.readOutput(at: "/bin/ps", arguments: ["-Aeo", "pcpu=,comm="],
                                               timeout: .seconds(3)) else { return nil }
        var cpu: [String: Double] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2, let percent = Double(fields[0]), percent.isFinite else { continue }
            let name = appName(String(fields[1]))
            cpu[name, default: 0] += percent
        }
        let ranked = cpu.sorted { $0.value > $1.value }.prefix(kept).map { (name: $0.key, percent: $0.value) }
        return ranked.isEmpty ? nil : ranked
    }

    private static func readMemory() -> [(name: String, bytes: UInt64)]? {
        let count = Int(proc_listallpids(nil, 0))
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: count + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return nil }
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var memory: [String: UInt64] = [:]
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            let length = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            guard length > 0, let bytes = footprint(pid) else { continue }
            let name = appName(String(decoding: path.prefix(Int(length)), as: UTF8.self))
            memory[name, default: 0] += bytes
        }
        let ranked = memory.sorted { $0.value > $1.value }.prefix(kept).map { (name: $0.key, bytes: $0.value) }
        return ranked.isEmpty ? nil : ranked
    }

    // The app a process belongs to: the outermost ".app" in its path, else the executable's own name.
    private static func appName(_ path: String) -> String {
        if let range = path.range(of: ".app/") {
            return String(path[..<range.lowerBound].split(separator: "/").last ?? Substring(path))
        }
        return String(path.split(separator: "/").last ?? Substring(path))
    }

    private static func footprint(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }
}

// All sampler state is confined to the poller's serial sampling queue.
private final class SystemStatsSampler: @unchecked Sendable {
    private var previousCPU: CPUCounters?
    private var previousGPUAt: TimeInterval?
    private var previousClientGPU: [UInt64: UInt64] = [:]
    private var hasGPUClientCounters = false
    private var previousVM: VMSample?
    private var topGPUApp: (name: String, percent: Double)?
    private var topGPUApps: [(name: String, percent: Double)] = []
    private var smoothedCPU = SmoothedMetric()
    private var smoothedGPU = SmoothedMetric()
    private var smoothedTemperature = SmoothedMetric()
    private let temperatures = SMCTemperatureReader()
    private let hostPort = mach_host_self()
    private lazy var pageSize: UInt64 = {
        var size: vm_size_t = 0
        return host_page_size(hostPort, &size) == KERN_SUCCESS ? UInt64(size) : 0
    }()
    private let physicalMemory = ProcessInfo.processInfo.physicalMemory
    private let clockStart = ContinuousClock.now
    var pressure = MemoryPressureLevel.read()

    deinit { mach_port_deallocate(mach_task_self_, hostPort) }

    func sample() -> SystemStatsReading {
        let time = clockStart.duration(to: .now).components
        let now = Double(time.seconds) + Double(time.attoseconds) / 1e18
        let counters = readCPUCounters(at: now)
        let cpuPercent = counters.flatMap { current -> Double? in
            guard let previousCPU, now > previousCPU.at, now - previousCPU.at <= 30,
                  previousCPU.states.count == current.states.count else { return nil }

            var totalDelta: UInt64 = 0
            var idleDelta: UInt64 = 0
            let stateCount = Int(CPU_STATE_MAX)
            for index in current.states.indices {
                let before = previousCPU.states[index]
                guard current.states[index] >= before else { return nil }
                let delta = UInt64(current.states[index] - before)
                totalDelta += delta
                if index % stateCount == Int(CPU_STATE_IDLE) { idleDelta += delta }
            }
            guard totalDelta > 0 else { return nil }
            return 100 * Double(totalDelta - min(totalDelta, idleDelta)) / Double(totalDelta)
        }
        previousCPU = counters

        let gpuPercent = smoothedGPU.update(readGPUPercent(now: now), at: now)
        let vm = readVM(at: now)
        let rates = vm?.rates(since: previousVM, pageSize: pageSize)
        previousVM = vm
        let used = vm.map { $0.usedBytes(pageSize: pageSize, physicalMemory: physicalMemory) }
        let swap = readSwap()
        let smoothed = smoothedTemperature.update(temperatures.readAverageCPU(at: now), at: now)
        let livePressure = MemoryPressureLevel.read()

        return SystemStatsReading(
            cpuPercent: smoothedCPU.update(cpuPercent, at: now),
            gpuPercent: gpuPercent,
            memoryPercent: used.flatMap { physicalMemory > 0 ? 100 * Double($0) / Double(physicalMemory) : nil },
            temperatureCelsius: smoothed,
            topGPUApp: topGPUApp,
            topGPUApps: topGPUApps,
            swapUsedBytes: swap?.xsu_used,
            physicalMemoryBytes: physicalMemory,
            compressedBytes: vm.map { UInt64($0.stats.compressor_page_count) * pageSize },
            swapWriteBytesPerSec: rates?.written,
            swapReadBytesPerSec: rates?.read,
            memoryPressureLevel: livePressure == .unknown ? pressure : livePressure
        )
    }

    private func readCPUCounters(at now: TimeInterval) -> CPUCounters? {
        var processorCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let result = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &processorCount,
            &info,
            &infoCount
        )
        guard result == KERN_SUCCESS, let info,
              processorCount > 0,
              infoCount >= processorCount * natural_t(CPU_STATE_MAX) else { return nil }

        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(bitPattern: info),
                vm_size_t(MemoryLayout<integer_t>.stride * Int(infoCount))
            )
        }

        let states = (0..<Int(infoCount)).map { UInt32(bitPattern: info[$0]) }
        return CPUCounters(states: states, at: now)
    }

    private struct GPUClient {
        let busy: UInt64
        let app: String?
    }

    // AGX reports lifetime nanoseconds per client. Take deltas before grouping by app,
    // so opening or closing a client doesn't change another client's utilization.
    private func readGPUClients() -> [UInt64: GPUClient]? {
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"), &accelerators) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(accelerators) }
        var clients: [UInt64: GPUClient] = [:]
        var scanned = false
        var accelerator = IOIteratorNext(accelerators)
        while accelerator != 0 {
            defer { IOObjectRelease(accelerator); accelerator = IOIteratorNext(accelerators) }
            var children: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(accelerator, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            scanned = true
            var child = IOIteratorNext(children)
            while child != 0 {
                defer { IOObjectRelease(child); child = IOIteratorNext(children) }
                let property = IORegistryEntryCreateCFProperty(child, "AppUsage" as CFString, kCFAllocatorDefault, 0)
                guard let apps = property?.takeRetainedValue() as? [[String: Any]] else { continue }
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS else { continue }
                hasGPUClientCounters = true
                let busy = apps.reduce(UInt64(0)) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
                let creator = IORegistryEntryCreateCFProperty(child, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
                let app = creator?.split(separator: ",", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces)
                clients[id] = GPUClient(busy: busy, app: app)
            }
        }
        return scanned && hasGPUClientCounters ? clients : nil
    }

    private func readGPUPercent(now: TimeInterval) -> Double? {
        topGPUApp = nil
        topGPUApps = []
        guard let clients = readGPUClients() else {
            previousGPUAt = nil
            previousClientGPU = [:]
            return nil
        }
        defer { previousGPUAt = now; previousClientGPU = clients.mapValues(\.busy) }
        guard let previousGPUAt, now > previousGPUAt, now - previousGPUAt <= 30 else { return nil }
        let scale = 100 / ((now - previousGPUAt) * 1_000_000_000)
        let deltas = GPUCounterDelta.deltas(current: clients.mapValues(\.busy), previous: previousClientGPU)
        var byApp: [String: Double] = [:]
        for (id, delta) in deltas where delta > 0 {
            if let app = clients[id]?.app, !app.isEmpty { byApp[app, default: 0] += Double(delta) }
        }
        topGPUApps = byApp.sorted { $0.value > $1.value }.prefix(5).map { (name: $0.key, percent: min(100, $0.value * scale)) }
        topGPUApp = topGPUApps.first
        return min(100, deltas.values.reduce(0.0) { $0 + Double($1) } * scale)
    }

    private func readSwap() -> xsw_usage? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0,
              size == MemoryLayout<xsw_usage>.size else { return nil }
        return usage
    }

    private func readVM(at now: TimeInterval) -> VMSample? {
        guard pageSize > 0 else { return nil }
        var stats = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        // REV1 supplies the compressor, swap and external-page fields used here.
        let revision1Count = MemoryLayout<vm_statistics64_data_t>.offset(of: \.swapped_count)!
            / MemoryLayout<integer_t>.size
        guard result == KERN_SUCCESS, Int(count) >= revision1Count else { return nil }
        return VMSample(stats: stats, at: now)
    }
}

enum GPUCounterDelta {
    static func deltas(current: [UInt64: UInt64], previous: [UInt64: UInt64]) -> [UInt64: UInt64] {
        current.reduce(into: [:]) { result, client in
            guard let before = previous[client.key], client.value >= before else { return }
            result[client.key] = client.value - before
        }
    }
}

struct SmoothedMetric {
    private var value: Double?
    private var lastValidAt: TimeInterval?

    mutating func update(_ raw: Double?, at now: TimeInterval) -> Double? {
        if let lastValidAt, now - lastValidAt > 10 { value = nil }
        if let raw, raw.isFinite {
            value = value.map { $0 + 0.3 * (raw - $0) } ?? raw
            lastValidAt = now
        }
        return value
    }
}

enum SystemStatsTemperature {
    // Highest sensor value the reader keeps; also the full scale of the temperature bar.
    static let fullScale: Double = 120

    static func isValid(_ value: Double) -> Bool { value.isFinite && value > 0 && value < fullScale }

    static func average(_ values: [Double]) -> Double? {
        let usable = values.filter(isValid)
        guard !usable.isEmpty else { return nil }
        return usable.reduce(0, +) / Double(usable.count)
    }

    static func decode(type: String, bytes: [UInt8]) -> Double? {
        let value: Double
        switch type {
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            let raw = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
            value = Double(Int16(bitPattern: raw)) / 256
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            value = Double(Float(bitPattern: bits))
        default:
            return nil
        }
        guard isValid(value) else { return nil }
        return value
    }
}

// SMC request layout and read calls adapted from Stats under its MIT license.
private final class SMCTemperatureReader {
    private typealias Bytes = (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    )

    private struct Version { var major: UInt8 = 0; var minor: UInt8 = 0; var build: UInt8 = 0; var reserved: UInt8 = 0; var release: UInt16 = 0 }
    private struct PowerLimits { var version: UInt16 = 0; var length: UInt16 = 0; var cpu: UInt32 = 0; var gpu: UInt32 = 0; var memory: UInt32 = 0 }
    private struct KeyInfo { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var attributes: UInt8 = 0 }
    private struct KeyData {
        var key: UInt32 = 0
        var version = Version()
        var powerLimits = PowerLimits()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private enum Command: UInt8 { case kernelIndex = 2; case readBytes = 5; case readKeyInfo = 9 }

    // These are the CPU average sensor keys enabled for this M5 Mac in Stats.
    private let cpuKeys = ["Tp00", "Tp04", "Tp0C", "Tp0G", "Tp0O", "Tp0R", "Tp0X", "Tp0a", "Tp0p", "Tp0u", "Tp0y"]
    private var connection: io_connect_t = 0
    private var keyInfo: [String: (size: UInt32, type: String)] = [:]
    private var unavailableKeys: Set<String> = []
    private var retryAt: TimeInterval = 0

    deinit { close() }

    func readAverageCPU(at now: TimeInterval) -> Double? {
        guard now >= retryAt else { return nil }
        guard openIfNeeded() else {
            retryAt = now + 60
            return nil
        }
        let readings = cpuKeys.compactMap { key -> Double? in
            guard let value = read(key), let decoded = SystemStatsTemperature.decode(type: value.type, bytes: value.bytes) else { return nil }
            return decoded
        }
        guard let average = SystemStatsTemperature.average(readings) else {
            close()
            retryAt = now + 60
            return nil
        }
        return average
    }

    private func openIfNeeded() -> Bool {
        guard connection == 0 else { return true }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSMC"), &iterator) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS
    }

    private func read(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard !unavailableKeys.contains(key) else { return nil }
        var input = KeyData()
        var output = KeyData()
        input.key = key.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        if keyInfo[key] == nil {
            input.data8 = Command.readKeyInfo.rawValue
            guard call(.kernelIndex, input: &input, output: &output),
                  (1...32).contains(output.keyInfo.dataSize) else {
                unavailableKeys.insert(key)
                return nil
            }
            let type = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: output.keyInfo.dataType >> $0) }
            keyInfo[key] = (output.keyInfo.dataSize, String(decoding: type, as: UTF8.self))
        }
        guard let info = keyInfo[key] else { return nil }
        input.keyInfo.dataSize = info.size
        input.data8 = Command.readBytes.rawValue
        guard call(.kernelIndex, input: &input, output: &output) else { return nil }
        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(info.size))) }
        return (info.type, bytes)
    }

    private func call(_ command: Command, input: inout KeyData, output: inout KeyData) -> Bool {
        var outputSize = MemoryLayout<KeyData>.stride
        let result = IOConnectCallStructMethod(
            connection,
            UInt32(command.rawValue),
            &input,
            MemoryLayout<KeyData>.stride,
            &output,
            &outputSize
        )
        return result == KERN_SUCCESS && outputSize == MemoryLayout<KeyData>.stride && output.result == 0
    }

    private func close() {
        guard connection != 0 else { return }
        IOServiceClose(connection)
        connection = 0
        keyInfo.removeAll()
        unavailableKeys.removeAll()
    }
}
