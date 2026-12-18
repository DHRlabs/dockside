import Darwin
import Foundation

@main
struct SystemStatsCheck {
    @MainActor static func main() async throws {
        deterministic()
        try checkTopProcesses()
        if CommandLine.arguments.contains("--hardware") {
            await hardwareSmoke()
        }
    }

    static func deterministic() {
        let pageSize: UInt64 = 16_384
        var first = vm_statistics64_data_t()
        first.active_count = 12
        first.inactive_count = 8
        first.speculative_count = 1
        first.wire_count = 4
        first.compressor_page_count = 3
        first.purgeable_count = 2
        first.external_page_count = 6
        first.swapouts = 8
        first.swapins = 2
        var next = first
        next.swapouts = 12
        next.swapins = 3
        next.pageouts = 500
        let earlier = VMSample(stats: first, at: 100)
        let later = VMSample(stats: next, at: 102)
        let rates = later.rates(since: earlier, pageSize: pageSize)!
        assert(earlier.usedBytes(pageSize: pageSize, physicalMemory: .max) == pageSize * 20)
        assert(rates.written == 32_768 && rates.read == 8_192)
        assert(later.rates(since: nil, pageSize: pageSize) == nil)
        assert(earlier.rates(since: later, pageSize: pageSize) == nil)
        assert(VMSample(stats: first, at: 103).rates(since: later, pageSize: pageSize) == nil)
        assert(VMSample(stats: next, at: 133).rates(since: later, pageSize: pageSize) == nil)
        assert(GPUCounterDelta.deltas(current: [2: 24, 3: 80, 4: 0], previous: [1: 200, 2: 20, 4: 4]) == [2: 4])
        var sensor = SmoothedMetric()
        assert(sensor.update(100, at: 0) == 100)
        assert(sensor.update(nil, at: 10) == 100)
        assert(sensor.update(nil, at: 10.1) == nil)
        assert(sensor.update(25, at: 11) == 25)

        assert([1, 2, 4, 0].map(MemoryPressureLevel.init(kernelValue:)) == [.normal, .warning, .critical, .unknown])

        func gb(_ value: Double) -> UInt64 { UInt64(value * Double(1 << 30)) }
        var reading = SystemStatsReading(memoryPercent: 18.5 / 24 * 100, swapUsedBytes: 0,
                                         physicalMemoryBytes: gb(24),
                                         compressedBytes: gb(6), swapWriteBytesPerSec: 0,
                                         swapReadBytesPerSec: 0,
                                         memoryPressureLevel: .normal)
        var gauge = MemoryGauge(reading: reading)
        assert(gauge.stage == .packing && gauge.stageLabel == "PACKING" && gauge.ssdCaption == "IDLE")
        assert(gauge.compressedFraction == 0.25 && gauge.ssdFraction == 0)
        reading.compressedBytes = gb(24) / 5
        assert(MemoryGauge(reading: reading).stage == .roomy)
        reading.compressedBytes! += 1
        assert(MemoryGauge(reading: reading).stage == .packing)
        reading.memoryPercent = 85
        reading.compressedBytes = 0
        assert(MemoryGauge(reading: reading).stage == .packing)
        reading.swapUsedBytes = gb(4.2)
        gauge = MemoryGauge(reading: reading)
        assert(gauge.stage == .full && gauge.ssdCaption == "IDLE · 4.2G" && !gauge.isWriting)
        assert(abs(gauge.ssdFraction - sqrt(4.2 / 24)) < 0.0001)
        for rate in [0.01, 199_999.0, 18_000_000.0, 40_000_000.0] {
            reading.swapWriteBytesPerSec = rate
            gauge = MemoryGauge(reading: reading)
            assert(gauge.stage == .spilling && gauge.isWriting)
            assert(gauge.ssdCaption == (rate < 1_000_000 ? "<1M/s" : rate == 18_000_000 ? "18M/s" : "40M/s"))
        }
        reading.swapUsedBytes = 0
        reading.swapWriteBytesPerSec = 40_000_001
        gauge = MemoryGauge(reading: reading)
        assert(gauge.stage == .flooded && gauge.ssdFraction == 0.25)
        reading.swapWriteBytesPerSec = 0
        reading.memoryPressureLevel = .critical
        assert(MemoryGauge(reading: reading).stage == .full)
        reading.swapWriteBytesPerSec = 1
        assert(MemoryGauge(reading: reading).stage == .flooded)
        reading.swapWriteBytesPerSec = 0
        reading.memoryPressureLevel = .warning
        reading.swapReadBytesPerSec = 499_999
        assert(MemoryGauge(reading: reading).stage == .full)
        reading.swapReadBytesPerSec = 500_000
        assert(MemoryGauge(reading: reading).stage == .spilling)
        reading.swapReadBytesPerSec = 8_000_000
        gauge = MemoryGauge(reading: reading)
        assert(gauge.stage == .spilling && !gauge.isWriting && gauge.ssdCaption == "R 8M/s")
        reading.swapReadBytesPerSec = 30_000_000
        assert(MemoryGauge(reading: reading).stage == .spilling)
        reading.swapReadBytesPerSec = 30_000_001
        gauge = MemoryGauge(reading: reading)
        assert(gauge.stage == .flooded && !gauge.isWriting && gauge.ssdCaption == "R 30M/s")

        reading.swapWriteBytesPerSec = 5_000_000
        reading.swapReadBytesPerSec = 5_000_000
        assert(MemoryGauge(reading: reading).isThrashingSample)
        assert(MemoryGauge(reading: reading, sustainedThrashCount: 2).stage == .spilling)
        assert(MemoryGauge(reading: reading, sustainedThrashCount: 3).stage == .flooded)
        reading.swapReadBytesPerSec = nil
        assert(!MemoryGauge(reading: reading).isThrashingSample)
        assert(MemoryGauge(reading: reading, sustainedThrashCount: 3).stage == .spilling)
        reading.memoryPressureLevel = .unknown
        reading.swapWriteBytesPerSec = 0
        assert(MemoryGauge(reading: reading).stage == .full)
        reading.swapUsedBytes = nil
        assert(MemoryGauge(reading: reading).stage == nil)
        reading.memoryPressureLevel = .normal
        reading.swapWriteBytesPerSec = nil
        assert(MemoryGauge(reading: reading).ssdCaption == "--")
        assert(MemoryGauge(reading: nil).stageLabel == "RAM" && MemoryGauge(reading: nil).ssdCaption == "--")

        assert(SystemStatsTemperature.average([45, 55, 120, .infinity]) == 50)
        assert(SystemStatsTemperature.decode(type: "sp78", bytes: [52, 128]) == 52.5)
        assert(SystemStatsTemperature.decode(type: "sp78", bytes: [0xff, 0]) == nil)
        assert(SystemStatsTemperature.decode(type: "flt ", bytes: [0, 0, 0x50, 0x42]) == 52)
        assert(TemperatureUnit.fahrenheit.formatted(52) == "126°F")
        assert(TemperatureUnit.celsius.formatted(52) == "52°C")
        assert(TemperatureUnit.celsius.formatted(51.7) == "52°C")
        assert(TemperatureUnit.fahrenheit.formatted(51.7) == "125°F")
        assert(TemperatureUnit.fahrenheit.formatted(nil) == "--°F")
        assert(TemperatureUnit.system.resolved(for: Locale(identifier: "en_US")) == .fahrenheit)
        assert(TemperatureUnit.system.resolved(for: Locale(identifier: "en_GB")) == .celsius)
        print("Deterministic VM, GPU, RAM tank stages, SSD activity, pressure, stale-metric and temperature checks passed")
    }

    static func checkTopProcesses() throws {
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            if index.isMultiple(of: 2) {
                precondition(TopProcesses.topCPU() != nil, "The CPU hover must read the actual process list")
            } else {
                precondition(TopProcesses.topMemory() != nil, "The RAM hover must read actual process footprints")
            }
        }
        print("Concurrent CPU and RAM hover reads passed")
        let cpuApps = TopProcesses.topCPUApps(limit: 5) ?? []
        let ramApps = TopProcesses.topMemoryApps(limit: 5) ?? []
        precondition(!cpuApps.isEmpty && cpuApps.count <= 5 && Set(cpuApps.map(\.name)).count == cpuApps.count
                     && zip(cpuApps, cpuApps.dropFirst()).allSatisfy { $0.percent >= $1.percent },
                     "The zoomed CPU view needs a ranked list of distinct apps")
        precondition(!ramApps.isEmpty && ramApps.count <= 5 && Set(ramApps.map(\.name)).count == ramApps.count
                     && zip(ramApps, ramApps.dropFirst()).allSatisfy { $0.bytes >= $1.bytes },
                     "The zoomed RAM view needs a ranked list of distinct apps")
        precondition(TopProcesses.topCPU()?.name != nil && TopProcesses.topMemory()?.name != nil)
        print("Ranked top-app lists passed")

        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let clock = SuspendingClock()
        for closesStdout in [false, true] {
            let pidFile = fixture.appendingPathComponent(closesStdout ? "closed" : "open")
            let child = """
                trap '' TERM
                printf '%s' "$$" > "$1"
                if [ "$2" = closed ]; then exec 1>&-; fi
                exec /bin/sleep 5
                """
            let start = clock.now
            let result = Subprocess.readOutput(at: "/bin/sh", arguments: ["-c", child, "sh", pidFile.path, pidFile.lastPathComponent],
                                               timeout: .milliseconds(400))
            precondition(result == nil && clock.now - start < .seconds(2), "A hanging child must time out with stdout open or closed")
            let pid = try pid_t(String(contentsOf: pidFile, encoding: .utf8))!
            let reapingDeadline = clock.now + .seconds(1)
            while kill(pid, 0) == 0 && clock.now < reapingDeadline { Thread.sleep(forTimeInterval: 0.01) }
            precondition(kill(pid, 0) == -1 && errno == ESRCH, "The timed-out child must be killed and reaped")
        }
        print("One subprocess deadline covers stdout and child exit, with SIGKILL and reaping when the child ignores SIGTERM")
    }

    @MainActor static func hardwareSmoke() async {
        var samples: [SystemStatsReading] = []
        let poller = SystemStatsPoller { samples.append($0) }
        poller.start()
        let deadline = Date().addingTimeInterval(8)
        while (samples.last?.swapWriteBytesPerSec == nil || samples.last?.cpuPercent == nil), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        poller.stop()
        guard let reading = samples.last, reading.physicalMemoryBytes > 0, let cpu = reading.cpuPercent,
              let ram = reading.memoryPercent, let writes = reading.swapWriteBytesPerSec else {
            fatalError("Live CPU, VM or swap counters did not produce a reading")
        }
        let warmup = reading.sampledAt.timeIntervalSince(samples[0].sampledAt)
        print("Live CPU and swap warm-up \(String(format: "%.2f", warmup))s")
        samples.removeAll()
        poller.start()
        let restartDeadline = Date().addingTimeInterval(8)
        while samples.isEmpty, Date() < restartDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        poller.stop()
        assert(samples.first?.cpuPercent != nil && samples.first?.swapWriteBytesPerSec != nil,
               "The first sample after restart should use the previous counters")
        print("Live restart retained CPU and swap baselines")
        print("Live CPU \(cpu)% · RAM \(ram)% · swap-out \(writes) bytes/s · pressure \(reading.memoryPressureLevel.rawValue)")
        if let gpu = reading.gpuPercent { print("Live GPU \(gpu)%") }
        else { print("GPU counters unavailable on this hardware or session") }
        if let celsius = reading.temperatureCelsius {
            print("Live temperature \(celsius)°C")
        } else { print("SMC temperature unavailable on this hardware or session") }
    }
}
