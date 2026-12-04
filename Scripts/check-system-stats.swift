import Darwin
import Foundation

@main
struct SystemStatsCheck {
    @MainActor static func main() async {
        deterministic()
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
        first.decompressions = 100
        var next = first
        next.swapouts = 12
        next.swapins = 3
        next.decompressions = 108
        next.pageouts = 500
        let earlier = VMSample(stats: first, at: 100)
        let later = VMSample(stats: next, at: 102)
        let rates = later.rates(since: earlier, pageSize: pageSize)!
        assert(earlier.usedBytes(pageSize: pageSize, physicalMemory: .max) == pageSize * 20)
        assert(rates.written == 32_768 && rates.read == 8_192 && rates.decompressed == 65_536)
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

        for (rate, expected) in [(0, SwapActivity.cold), (199_999, .cold), (200_000, .trickle),
                                 (5_000_000, .scratching), (40_000_000, .scratching), (40_000_001, .grinding)] {
            assert(SwapActivity(bytesPerSecond: Double(rate)) == expected)
        }
        assert(SwapActivity.cold.cycle == nil)
        assert(SwapActivity.trickle.cycle! > SwapActivity.grinding.cycle!)
        let gibibyte = Double(1 << 30)
        assert(MemoryGauge.shortGB(UInt64(9.94 * gibibyte)) == "9.9G")
        assert(MemoryGauge.shortGB(UInt64(9.96 * gibibyte)) == "10G")
        var reading = SystemStatsReading(memoryPercent: 75, swapUsedBytes: 10 * (1 << 30),
                                         physicalMemoryBytes: 40 * (1 << 30), memoryUsedBytes: 30 * (1 << 30),
                                         compressedBytes: 9 * (1 << 30), swapReadBytesPerSec: 499_999,
                                         decompressionBytesPerSec: 19_999_999, memoryPressureLevel: .normal)
        var gauge = MemoryGauge(reading: reading)
        assert(gauge.readout == "10G" && gauge.showsHeadroom && gauge.parkedSwap == reading.swapUsedBytes)
        assert(gauge.activity == .cold && gauge.drag == .normal)
        assert(abs(gauge.swapEnd - 0.86) < 0.0001 && abs(gauge.squeezeStart - 0.72 * 75 / 85 * 0.7) < 0.0001)
        reading.memoryPercent = 85
        reading.swapUsedBytes = 14 * (1 << 30)
        gauge = MemoryGauge(reading: reading)
        assert(gauge.physicalEnd == 0.72 && gauge.readout == "FULL" && gauge.drag == .normal)
        assert(!gauge.showsHeadroom && !gauge.showsOverflow && gauge.parkedSwap == 14 * (1 << 30) && gauge.swapRate == nil)
        reading.swapWriteBytesPerSec = 18_000_000
        gauge = MemoryGauge(reading: reading)
        assert(gauge.readout == "+14G" && gauge.activity == .scratching && gauge.drag == .normal)
        assert(gauge.showsOverflow && gauge.parkedSwap == nil && gauge.swapRate == 18_000_000)
        reading.swapWriteBytesPerSec = 0
        reading.swapReadBytesPerSec = 500_000
        gauge = MemoryGauge(reading: reading)
        assert(gauge.readout == "+14G" && gauge.activity == .cold && gauge.drag == .tight)
        assert(gauge.showsOverflow && gauge.parkedSwap == nil && gauge.swapRate == nil)
        reading.swapUsedBytes = 0
        reading.swapReadBytesPerSec = 5_000_000
        assert(MemoryGauge(reading: reading).readout == "FULL" && MemoryDrag(reading) == .drag)
        reading.swapWriteBytesPerSec = 18_000_000
        assert(MemoryGauge(reading: reading).swapRate == nil)
        reading.memoryPercent = 84
        assert(MemoryGauge(reading: reading).swapRate == 18_000_000)
        reading.swapReadBytesPerSec = 30_000_001
        assert(MemoryDrag(reading) == .high)
        reading.swapReadBytesPerSec = nil
        reading.memoryPressureLevel = .critical
        assert(MemoryDrag(reading) == .high)
        reading.memoryPressureLevel = .warning
        assert(MemoryDrag(reading) == .drag)
        reading.memoryPressureLevel = .normal
        reading.decompressionBytesPerSec = 20_000_000
        assert(MemoryDrag(reading) == .tight)
        assert([1, 2, 4, 0].map(MemoryPressureLevel.init(kernelValue:)) == [.normal, .warning, .critical, .unknown])

        // COMP: heavy compression announces itself even when kernel pressure says normal, and
        // every real pressure tier still outranks it.
        let physical = UInt64(40 * gibibyte)
        var comp = SystemStatsReading(memoryPercent: 78, swapUsedBytes: 0, physicalMemoryBytes: physical,
                                      memoryUsedBytes: 31 * (1 << 30), compressedBytes: UInt64(11.7 * gibibyte),
                                      memoryPressureLevel: .normal)
        var status = MemoryGauge(reading: comp)
        assert(status.drag == .normal && status.status == .compressed && status.status.label == "COMP")
        assert(status.heavilyCompressed && status.showsCompressedSize)
        comp.compressedBytes = physical / 5 - 1
        status = MemoryGauge(reading: comp)
        assert(status.status == .normal && !status.heavilyCompressed && status.showsCompressedSize)
        comp.compressedBytes = physical / 5
        assert(MemoryGauge(reading: comp).status == .compressed)
        comp.compressedBytes = physical / 10 - 1
        status = MemoryGauge(reading: comp)
        assert(status.status == .normal && !status.showsCompressedSize)
        comp.compressedBytes = physical / 5
        for (level, expected, label) in [(MemoryPressureLevel.warning, MemoryStatus.drag, "DRAG"),
                                         (.critical, .high, "HIGH")] {
            comp.memoryPressureLevel = level
            assert(MemoryGauge(reading: comp).status == expected && expected.label == label)
        }
        comp.memoryPressureLevel = .normal
        comp.decompressionBytesPerSec = 20_000_000
        assert(MemoryGauge(reading: comp).status == .tight && MemoryStatus.tight.label == "TIGHT")
        comp.decompressionBytesPerSec = nil
        comp.compressedBytes = nil
        assert(MemoryGauge(reading: comp).status == .normal && MemoryStatus.normal.label == "RAM")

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
        print("Deterministic VM, GPU, swap, RAM wall and rounding, pressure, COMP status, stale-metric and temperature checks passed")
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
            print("Live temperature \(celsius)°C · \(reading.temperatureSensorCount ?? 0) sensors")
        } else { print("SMC temperature unavailable on this hardware or session") }
    }
}
