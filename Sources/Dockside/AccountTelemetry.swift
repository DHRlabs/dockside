import Foundation

/// Optional detail an Agent Ladder `/api/usage` account can carry beside its windows: the feed's verdict and
/// headroom ratio, the per-machine token split, and the draw guard. Every field is optional and decodes on its
/// own, so a malformed or missing field never keeps the account's windows from decoding.
struct MachineShare: Codable, Equatable {
    let name: String
    let tokens: Int
    let share: Double
    let percent: Double?
}

/// One finished window kept in a machine usage history.
struct PastWindow: Codable, Equatable {
    let startsAt: Date?
    let resetsAt: Date?
    let used: Double
    let tokens: Int
}

/// One window's token total, its split across machines (largest share first), and the windows before it.
struct MachineWindow: Codable, Equatable {
    let used: Double?
    let tokens: Int
    let machines: [MachineShare]
    let history: [PastWindow]

    private enum CodingKeys: String, CodingKey { case used, tokens, machines, history }
    private enum ShareKeys: String, CodingKey { case tokens, share, percent }

    init(used: Double?, tokens: Int, machines: [MachineShare], history: [PastWindow]) {
        self.used = used
        self.tokens = tokens
        self.machines = Self.ordered(machines)
        self.history = history
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let windowUsed = TelemetryNumber.percent(container, .used)
        used = windowUsed
        tokens = TelemetryNumber.count(container, .tokens) ?? 0
        let shares = (try? container.decodeIfPresent([String: Lenient<RawShare>].self, forKey: .machines)) ?? [:]
        machines = Self.ordered(shares.compactMap { name, raw in
            guard let item = raw.value else { return nil }
            let percent = item.percent ?? item.share.flatMap { share in windowUsed.map { min(100, share * $0) } }
            let share: Double
            if let explicit = item.share {
                share = explicit
            } else if let explicitPercent = item.percent, let windowUsed, windowUsed > 0 {
                share = min(1, explicitPercent / windowUsed)
            } else if let explicitPercent = item.percent {
                share = explicitPercent / 100
            } else {
                return nil
            }
            return MachineShare(name: name, tokens: item.tokens, share: share, percent: percent)
        })
        history = ((try? container.decodeIfPresent([Lenient<PastWindow>].self, forKey: .history)) ?? [])
            .compactMap(\.value)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(used, forKey: .used)
        try container.encode(tokens, forKey: .tokens)
        var shares = container.nestedContainer(keyedBy: DynamicKey.self, forKey: .machines)
        for machine in machines {
            var item = shares.nestedContainer(keyedBy: ShareKeys.self, forKey: DynamicKey(machine.name))
            try item.encode(machine.tokens, forKey: .tokens)
            try item.encode(machine.share, forKey: .share)
            try item.encodeIfPresent(machine.percent, forKey: .percent)
        }
        try container.encode(history, forKey: .history)
    }

    private static func ordered(_ machines: [MachineShare]) -> [MachineShare] {
        machines.sorted { $0.share == $1.share ? $0.name < $1.name : $0.share > $1.share }
    }

    private struct RawShare: Decodable {
        let tokens: Int
        let share: Double?
        let percent: Double?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: ShareKeys.self)
            func corrupt(_ key: ShareKeys) -> DecodingError {
                .dataCorruptedError(forKey: key, in: container, debugDescription: "Invalid share")
            }
            if container.contains(.tokens), (try? container.decodeNil(forKey: .tokens)) == false,
               TelemetryNumber.count(container, .tokens) == nil {
                throw corrupt(.tokens)
            }
            let hasShare = container.contains(.share) && (try? container.decodeNil(forKey: .share)) == false
            let rawShare = TelemetryNumber.double(container, .share)
            if hasShare {
                guard let rawShare, rawShare.isFinite, (0...1).contains(rawShare) else { throw corrupt(.share) }
            }
            let hasPercent = container.contains(.percent) && (try? container.decodeNil(forKey: .percent)) == false
            let rawPercent = TelemetryNumber.double(container, .percent)
            if hasPercent {
                guard let rawPercent, rawPercent.isFinite, (0...100).contains(rawPercent) else { throw corrupt(.percent) }
            }
            guard rawShare != nil || rawPercent != nil else { throw corrupt(.share) }
            tokens = TelemetryNumber.count(container, .tokens) ?? 0
            share = rawShare
            percent = rawPercent
        }
    }
}

extension PastWindow {
    private enum CodingKeys: String, CodingKey { case startsAt = "starts_at", resetsAt = "resets_at", used, tokens }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An exhausted window reads a little over 100; anything further out is not a usage figure.
        guard let used = TelemetryNumber.percent(container, .used) else {
            throw DecodingError.dataCorruptedError(forKey: .used, in: container, debugDescription: "No usage")
        }
        startsAt = UsageDate.parse(try? container.decodeIfPresent(String.self, forKey: .startsAt))
        resetsAt = UsageDate.parse(try? container.decodeIfPresent(String.self, forKey: .resetsAt))
        self.used = used
        tokens = TelemetryNumber.count(container, .tokens) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(startsAt.map(UsageDate.format), forKey: .startsAt)
        try container.encodeIfPresent(resetsAt.map(UsageDate.format), forKey: .resetsAt)
        try container.encode(used, forKey: .used)
        try container.encode(tokens, forKey: .tokens)
    }
}

struct MachineUsage: Codable, Equatable {
    let sevenDay: MachineWindow?
    let fiveHour: MachineWindow?

    private enum CodingKeys: String, CodingKey { case sevenDay = "seven_day", fiveHour = "five_hour" }

    init(sevenDay: MachineWindow?, fiveHour: MachineWindow?) {
        self.sevenDay = sevenDay
        self.fiveHour = fiveHour
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sevenDay = try? container.decodeIfPresent(MachineWindow.self, forKey: .sevenDay)
        fiveHour = try? container.decodeIfPresent(MachineWindow.self, forKey: .fiveHour)
    }
}

/// The feed's draw guard: whether this account may be drawn on now, and what it holds back.
struct DrawGuard: Codable, Equatable {
    let allowed: Bool
    let sweep: Bool
    let sweepHours: Double?
    let reserve: Double?
    let reserveFor: [String]
    let hoursLeft: Double?
    let fiveHourMax: Double?
    let basis: String?
    let reason: String?

    private enum CodingKeys: String, CodingKey {
        case allowed, sweep, reserve, basis, reason
        case sweepHours = "sweep_hours", reserveFor = "reserve_for", hoursLeft = "hours_left",
             fiveHourMax = "five_hour_max"
    }

    init(allowed: Bool, sweep: Bool = false, sweepHours: Double? = nil, reserve: Double? = nil,
         reserveFor: [String] = [], hoursLeft: Double? = nil, fiveHourMax: Double? = nil, basis: String? = nil,
         reason: String? = nil) {
        self.allowed = allowed
        self.sweep = sweep
        self.sweepHours = sweepHours
        self.reserve = reserve
        self.reserveFor = reserveFor
        self.hoursLeft = hoursLeft
        self.fiveHourMax = fiveHourMax
        self.basis = basis
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        allowed = try container.decode(Bool.self, forKey: .allowed)
        sweep = (try? container.decodeIfPresent(Bool.self, forKey: .sweep)) ?? false
        sweepHours = TelemetryNumber.measure(container, .sweepHours)
        reserve = TelemetryNumber.percent(container, .reserve)
        reserveFor = ((try? container.decodeIfPresent([Lenient<String>].self, forKey: .reserveFor)) ?? [])
            .compactMap(\.value)
        hoursLeft = TelemetryNumber.measure(container, .hoursLeft)
        fiveHourMax = TelemetryNumber.percent(container, .fiveHourMax)
        basis = try? container.decodeIfPresent(String.self, forKey: .basis)
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct AccountTelemetry: Codable, Equatable {
    let verdict: String?
    let reason: String?
    /// The feed's headroom ratio (`r`).
    let headroomRatio: Double?
    let source: String?
    let ageSeconds: Int?
    /// When this Dockside received the telemetry, so a cached age keeps counting up instead of freezing.
    let observedAt: Date?
    let machineUsage: MachineUsage?
    let drawGuard: DrawGuard?

    private enum CodingKeys: String, CodingKey {
        case verdict, reason, source
        case headroomRatio = "r", ageSeconds = "age_seconds", machineUsage = "machine_usage",
             drawGuard = "draw_guard", spareDraw = "spare_draw", observedAt = "observed_at"
    }

    init(verdict: String? = nil, reason: String? = nil, headroomRatio: Double? = nil, source: String? = nil,
         ageSeconds: Int? = nil, observedAt: Date? = nil, machineUsage: MachineUsage? = nil,
         drawGuard: DrawGuard? = nil) {
        self.verdict = verdict
        self.reason = reason
        self.headroomRatio = headroomRatio
        self.source = source
        self.ageSeconds = ageSeconds
        self.observedAt = observedAt
        self.machineUsage = machineUsage
        self.drawGuard = drawGuard
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        verdict = try? container.decodeIfPresent(String.self, forKey: .verdict)
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        headroomRatio = TelemetryNumber.measure(container, .headroomRatio)
        source = try? container.decodeIfPresent(String.self, forKey: .source)
        ageSeconds = TelemetryNumber.count(container, .ageSeconds).flatMap { $0 <= Self.maxAgeSeconds ? $0 : nil }
        observedAt = UsageDate.parse(try? container.decodeIfPresent(String.self, forKey: .observedAt))
        machineUsage = try? container.decodeIfPresent(MachineUsage.self, forKey: .machineUsage)
        drawGuard = (try? container.decodeIfPresent(DrawGuard.self, forKey: .drawGuard))
            ?? (try? container.decodeIfPresent(DrawGuard.self, forKey: .spareDraw))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(verdict, forKey: .verdict)
        try container.encodeIfPresent(reason, forKey: .reason)
        try container.encodeIfPresent(headroomRatio, forKey: .headroomRatio)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(ageSeconds, forKey: .ageSeconds)
        try container.encodeIfPresent(observedAt.map(UsageDate.format), forKey: .observedAt)
        try container.encodeIfPresent(machineUsage, forKey: .machineUsage)
        try container.encodeIfPresent(drawGuard, forKey: .drawGuard)
    }

    /// Largest age accepted from a feed (100 years in seconds), keeping elapsed-time addition well clear of overflow.
    static let maxAgeSeconds = 100 * 365 * 86_400

    /// Reads the telemetry off an account's own keys; nil when the account carries none of it.
    static func read(from decoder: Decoder) -> AccountTelemetry? {
        guard let telemetry = try? AccountTelemetry(from: decoder), telemetry.hasDetail else { return nil }
        // Only stamp receipt time when there is a feed age to advance; otherwise unchanged reads stay equal.
        guard telemetry.ageSeconds != nil else { return telemetry }
        return telemetry.received(at: telemetry.observedAt ?? Date())
    }

    /// This telemetry stamped with the moment it arrived.
    func received(at date: Date) -> AccountTelemetry {
        // Whole seconds, which is what the cache stores, so a saved reading compares equal to a fresh one.
        AccountTelemetry(verdict: verdict, reason: reason, headroomRatio: headroomRatio, source: source,
                         ageSeconds: ageSeconds,
                         observedAt: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)), machineUsage: machineUsage, drawGuard: drawGuard)
    }

    /// True when the feed sent any detail: a verdict, ratio, machine split, draw guard, source or age.
    var hasDetail: Bool {
        verdict != nil || reason != nil || headroomRatio != nil || machineUsage != nil || drawGuard != nil
            || source != nil || ageSeconds != nil
    }

    /// The age the feed reported plus the time since it arrived, so a cached account keeps aging.
    func age(at now: Date) -> Int? {
        guard let ageSeconds else { return nil }
        let base = max(0, ageSeconds)
        let elapsed = observedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
        let (total, overflow) = base.addingReportingOverflow(Int(min(elapsed, 1e9)))
        return overflow ? Int.max : total
    }

    /// "Back off", "Full", "OK": the feed's verdict as a short title, or nil when it sent none.
    var verdictTitle: String? {
        guard let verdict, !verdict.isEmpty else { return nil }
        switch verdict.lowercased() {
        case "ok": return "OK"
        default:
            let words = verdict.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }
}

private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

private struct DynamicKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Numbers in the feed may arrive as integers or decimals; neither may ever fail the account, and none that is
/// out of range is kept, so no infinity or NaN can reach a cache write.
private enum TelemetryNumber {
    static func double<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Double? {
        if let value = try? container.decodeIfPresent(Double.self, forKey: key), value.isFinite { return value }
        return nil
    }

    /// A finite, non-negative measure (ratio, hours, reserve), or nil.
    static func measure<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Double? {
        guard let value = double(container, key), value >= 0, value <= 1e9 else { return nil }
        return value
    }

    /// A usage percent: 0...105 (an exhausted window reads a little over 100), clamped to 0...100; else nil.
    static func percent<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Double? {
        guard let value = double(container, key), (0...105).contains(value) else { return nil }
        return min(100, value)
    }

    static func int<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Int? {
        if let value = try? container.decodeIfPresent(Int.self, forKey: key) { return value }
        guard let value = double(container, key), abs(value) < 9e15 else { return nil }
        return Int(value.rounded())
    }

    /// A non-negative whole number (tokens, seconds), or nil.
    static func count<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Int? {
        guard let value = int(container, key), value >= 0 else { return nil }
        return value
    }
}
