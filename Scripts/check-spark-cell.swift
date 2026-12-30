import AppKit
import Network
import os

private final class FixtureDefaults: UserDefaults {
    var sparkURL: URL?
    var feedURL: URL?
    var sparkShown = true

    override func object(forKey defaultName: String) -> Any? {
        defaultName == DocksideSettings.Toggle.spark.rawValue ? sparkShown : super.object(forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool {
        defaultName == DocksideSettings.Toggle.spark.rawValue ? sparkShown : super.bool(forKey: defaultName)
    }

    override func string(forKey defaultName: String) -> String? {
        switch defaultName {
        case "SparkStatusURL": return sparkURL?.absoluteString
        case "UsageFeedURL": return feedURL?.absoluteString
        // A feed that covers every local provider, so no local poller runs.
        case "UsageFeedAccounts": return feedURL == nil ? nil : "claude,codex,antigravity"
        default: return nil
        }
    }
}

private let model = "DeepSeek-V4.1-Flash-1017"
private let secondModel = "Qwen3-Coder"

@MainActor private var failures = 0

@MainActor
private func check(_ passed: Bool, _ description: String) {
    if !passed { failures += 1 }
    print("\(passed ? "PASS" : "FAIL") \(description)")
}

private enum Reply: Sendable {
    case http(Int, String)
    case disconnect
    /// A valid header, then one byte a second.
    case trickle

    static func spark(reachable: Bool = true, models: [String] = [model], tps: Double? = 15.8,
                      running: Int = 2, waiting: Int = 1, lanesTotal: Int = 4,
                      checkedAt: String = "2026-12-12T16:21:00Z") -> Self {
        let reading: [String: Any] = [
            "reachable": reachable, "models": models, "tps": tps as Any? ?? NSNull(),
            "tps_at": tps.map { _ in "2026-12-12T16:09:00Z" } as Any? ?? NSNull(),
            "running": running, "waiting": waiting,
            "lanes_total": lanesTotal, "lanes_ours": 2, "checked_at": checkedAt
        ]
        let data = try! JSONSerialization.data(withJSONObject: ["accounts": [], "spark": reading])
        return .http(200, String(decoding: data, as: UTF8.self))
    }
}

private enum SparkFixture {
    private struct State {
        var reply = Reply.http(503, "")
        var requests = 0
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var reply: Reply {
        set { state.withLock { $0.reply = newValue } }
        get { state.withLock { $0.reply } }
    }

    static var requests: Int { state.withLock { $0.requests } }

    static func response(method: String?, path: String?) -> Reply {
        precondition(method == "GET" && (path == "/api/usage" || path == "/api/usage?source=b"),
                     "Unexpected Spark request: \(method ?? "-") \(path ?? "-")")
        return state.withLock {
            $0.requests += 1
            return $0.reply
        }
    }

    static func listen() async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "SparkFixture")
        let states = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { states.continuation.yield($0) }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            readRequest(connection)
        }
        listener.start(queue: queue)
        for await status in states.stream {
            switch status {
            case .ready:
                listener.stateUpdateHandler = nil
                return listener
            case .waiting(let error), .failed(let error):
                listener.cancel()
                throw error
            default:
                continue
            }
        }
        preconditionFailure("Spark fixture stopped before listening")
    }

    private static func trickle(_ connection: NWConnection) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            connection.send(content: Data(" ".utf8), completion: .contentProcessed { error in
                if error == nil { trickle(connection) } else { connection.cancel() }
            })
        }
    }

    private static func readRequest(_ connection: NWConnection, headers: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, complete, error in
            var headers = headers
            if let data { headers.append(data) }
            guard headers.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if complete || error != nil || headers.count > 8192 {
                    connection.cancel()
                } else {
                    readRequest(connection, headers: headers)
                }
                return
            }
            let requestLine = String(decoding: headers, as: UTF8.self).components(separatedBy: "\r\n")[0]
            let parts = requestLine.split(separator: " ")
            precondition(parts.count == 3, "Invalid Spark request line")
            switch response(method: String(parts[0]), path: String(parts[1])) {
            case .disconnect:
                connection.cancel()
            case .trickle:
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 600\r\n\r\n{"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in trickle(connection) })
            case .http(let status, let body):
                let reason = status == 200 ? "OK" : "Service Unavailable"
                let message = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\n"
                    + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(message.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}

// The sandbox can deny binding a loopback socket. In that case only the external service is faked.
private final class SparkFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        switch SparkFixture.response(method: request.httpMethod, path: request.url?.path) {
        case .disconnect, .trickle:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .http(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private extension SparkPoller {
    var checkTimer: Timer? { timer }
}

@MainActor
private func waitForPoll(_ poller: SparkPoller, replacing previous: Timer? = nil) async -> Timer {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(12)
    while clock.now < deadline {
        if let timer = poller.checkTimer, timer !== previous, timer.isValid {
            precondition((14...15.1).contains(timer.fireDate.timeIntervalSinceNow), "Spark must poll every 15 seconds")
            return timer
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    preconditionFailure("Spark poll did not finish")
}

@MainActor
private func checkPolling(url: URL, session: URLSession?) async -> (busy: SparkStatus, eight: SparkStatus, offline: SparkStatus) {
    let defaults = FixtureDefaults()
    defaults.sparkURL = url
    var latest: SparkStatus?
    // Reading times are fixed in the fixture, so the poller's clock follows the last reply's checked_at.
    let clock = OSAllocatedUnfairLock(initialState: UsageDate.parse("2026-12-12T16:21:30Z")!)
    let poller = SparkPoller(defaults: defaults, session: session, now: { clock.withLock { $0 } }) { latest = $0 }
    poller.start()
    defer { poller.stop() }
    var timer = await waitForPoll(poller)
    precondition(latest == nil && SparkFixture.requests == 1, "The initial HTTP error should keep Spark hidden")

    func poll(_ reply: Reply, clockAt: Date? = nil) async -> SparkStatus? {
        if let clockAt { clock.withLock { $0 = clockAt } }
        else if case .http(200, let body) = reply,
                let range = body.range(of: #"checked_at":"([^"]+)""#, options: .regularExpression) {
            let stamp = body[range].dropFirst(13).dropLast()
            clock.withLock { $0 = UsageDate.parse(String(stamp))!.addingTimeInterval(30) }
        }
        SparkFixture.reply = reply
        let requests = SparkFixture.requests
        timer.fire()
        timer = await waitForPoll(poller, replacing: timer)
        precondition(SparkFixture.requests > requests, "The Spark timer did not make a request")
        return latest
    }

    let noSpeed = await poll(.spark(tps: nil, running: 0, waiting: 0))!
    precondition(noSpeed.reachable && noSpeed.tps == nil && noSpeed.speedText == nil)

    let partial = await poll(.http(200, #"{"spark":{"reachable":true,"tps":9.5}}"#))!
    check(partial.reachable && partial.tps == 9.5 && partial.models.isEmpty && partial.running == 0
          && partial.waiting == 0 && partial.lanesTotal == 4 && partial.lanesOurs == 0,
          "Missing model and lane fields preserve the speed and use the contract defaults")

    let busy = await poll(.spark())!
    precondition(busy.reachable && busy.models == [model] && busy.tps == 15.8)
    precondition(busy.running == 2 && busy.waiting == 1 && busy.lanesTotal == 4 && busy.lanesOurs == 2)
    precondition(busy.tpsAt == UsageDate.parse("2026-12-12T16:09:00Z"))
    precondition(busy.checkedAt == UsageDate.parse("2026-12-12T16:21:00Z"))
    precondition(busy.stateText(at: Date()) == "2 of 4 busy")
    precondition(busy.speedText == 15.8.formatted(.number.precision(.fractionLength(1))))

    let idle = await poll(.spark(running: 0, waiting: 0))!
    let idleStart = idle.idleSince!
    precondition(idle.reachable && idle.tps == busy.tps && idle.tpsAt == busy.tpsAt)
    precondition(idle.running == 0 && idle.waiting == 0 && idle.stateText(at: idleStart + 12 * 60) == "idle 12m")

    let cached = await poll(.spark(reachable: false, running: 0, waiting: 0, checkedAt: "2026-12-12T16:30:30Z"))!
    let resumed = await poll(.spark(running: 0, waiting: 0, checkedAt: "2026-12-12T16:31:00Z"))!
    check(!cached.reachable && cached.idleSince == idleStart && resumed.reachable
          && resumed.stateText(at: resumed.checkedAt!) == "idle 10m", "Idle 10m survives an offline reading")
    let lost = await poll(.disconnect)!
    let unavailable = await poll(.http(503, ""))!
    let restored = await poll(.spark(running: 0, waiting: 0, checkedAt: "2026-12-12T16:32:00Z"))!
    check(!lost.reachable && !unavailable.reachable && restored.reachable && restored.idleSince == resumed.idleSince,
          "Consecutive transport failures preserve the idle clock")

    let cachedBusy = await poll(.spark(reachable: false, running: 2, checkedAt: "2026-12-12T16:40:00Z"))!
    let afterBusy = await poll(.spark(running: 0, waiting: 0, checkedAt: "2026-12-12T16:41:00Z"))!
    check(!cachedBusy.reachable && cachedBusy.idleSince == nil && afterBusy.idleSince == afterBusy.checkedAt
          && afterBusy.stateText(at: afterBusy.checkedAt!) == "idle",
          "A cached busy reading clears the idle clock, so the next idle reading is not idle 10m")

    let eight = await poll(.spark(running: 4, lanesTotal: 8, checkedAt: "2026-12-12T16:32:15Z"))!
    let restarted = await poll(.spark(running: 0, waiting: 0, checkedAt: "2026-12-12T16:32:30Z"))!
    check(eight.idleSince == nil && restarted.idleSince == restarted.checkedAt, "Busy activity restarts the idle clock")

    let hostedModels = [model, secondModel]
    let two = await poll(.spark(models: hostedModels))!
    precondition(two.reachable && two.models == hostedModels && two.tps == 15.8)

    let offline = await poll(.spark(reachable: false, models: hostedModels))!
    precondition(!offline.reachable && offline.models == two.models && offline.tps == two.tps)
    precondition(offline.stateText(at: Date()) == "offline")
    let offlineSpoken = SparkDrawing.accessibilityText(offline, at: Date())
    check(offlineSpoken.contains("15.8 tokens per second last reading") && !offlineSpoken.contains("live"),
          "VoiceOver calls an offline cached speed the last reading, never live: \(offlineSpoken)")

    // A successful snapshot whose own checked_at is older than the freshness window stops showing activity.
    let live = await poll(.spark(models: hostedModels, lanesTotal: 8, checkedAt: "2026-12-12T17:00:00Z"))!
    precondition(live.reachable && live.running == 2)
    let stalled = await poll(.spark(models: hostedModels, lanesTotal: 8, checkedAt: "2026-12-12T17:00:00Z"),
                             clockAt: UsageDate.parse("2026-12-12T17:10:00Z")!)!
    check(!stalled.reachable && stalled.running == 0 && stalled.waiting == 0 && stalled.stateText(at: Date()) == "stale",
          "A snapshot stalled for ten minutes shows stale, not live activity")
    let partialOffline = await poll(.http(200, #"{"spark":{"reachable":false,"tps":9.5}}"#))!
    check(!partialOffline.reachable && partialOffline.models == hostedModels && partialOffline.lanesTotal == 8
          && partialOffline.lanesOurs == 2, "A partial offline snapshot keeps the cached models and lane counts")
    let totalOnly = await poll(.http(200, #"{"spark":{"reachable":false,"tps":9.5,"lanes_total":6}}"#))!
    check(!totalOnly.reachable && totalOnly.lanesTotal == 6 && totalOnly.lanesOurs == 2,
          "An offline total updates without clearing omitted owned lanes")
    let nullOurs = await poll(.http(200, #"{"spark":{"reachable":false,"tps":9.5,"lanes_total":5,"lanes_ours":null}}"#))!
    check(nullOurs.lanesTotal == 5 && nullOurs.lanesOurs == 2,
          "An offline total updates without clearing null owned lanes")
    let nullTotal = await poll(.http(200, #"{"spark":{"reachable":false,"tps":9.5,"lanes_total":null,"lanes_ours":0}}"#))!
    check(nullTotal.lanesTotal == 5 && nullTotal.lanesOurs == 0,
          "An explicit zero owned lanes updates independently of a null total")
    let zeroLanes = await poll(.http(200, #"{"spark":{"reachable":true,"tps":9.5,"lanes_total":0,"lanes_ours":0}}"#))!
    check(zeroLanes.lanesTotal == 0 && zeroLanes.stateText(at: Date()) == "no lanes",
          "A Spark reporting zero lanes keeps zero instead of clamping to one lane")

    for failure in [Reply.disconnect, .http(503, ""), .http(200, "{"), .http(200, "{\"accounts\":[]}")] {
        let recovered = await poll(.spark(models: hostedModels))!
        precondition(recovered.reachable, "A valid reply should restore Spark")
        let failed = await poll(failure)!
        precondition(!failed.reachable && failed.models == two.models && failed.tps == two.tps,
                     "A failed request should hold the last known values")
    }
    print("Spark poll -> hidden until a usable reply; busy, idle, two models, offline and recovery passed")
    print("Spark poll -> 15-second timer; HTTP error, disconnect, invalid JSON and missing data hold the last reading")

    defaults.sparkURL = nil
    let requests = SparkFixture.requests
    timer.fire()
    _ = await waitForPoll(poller, replacing: timer)
    precondition(latest == nil && SparkFixture.requests == requests, "Removing the setting must hide Spark and skip requests")
    print("Spark setting -> clearing the URL hides the cell and skips the request")
    return (busy, eight, offline)
}

private func sparkStatus(reachable: Bool, tps: Double?, running: Int, lanesTotal: Int, lanesOurs: Int) -> SparkStatus {
    let reading: [String: Any] = [
        "reachable": reachable, "models": [model], "tps": tps as Any? ?? NSNull(),
        "running": running, "waiting": 0, "lanes_total": lanesTotal, "lanes_ours": lanesOurs
    ]
    let data = try! JSONSerialization.data(withJSONObject: reading)
    return try! JSONDecoder().decode(SparkStatus.self, from: data)
}

@MainActor
private func render(_ view: NSView, dark: Bool, scale: Int = 4) -> NSBitmapImageRep {
    let width = Int(ceil(view.bounds.width))
    let height = Int(ceil(view.bounds.height))
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    image.size = NSSize(width: width, height: height)
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    view.appearance = appearance
    let context = NSGraphicsContext(bitmapImageRep: image)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    appearance.performAsCurrentDrawingAppearance {
        DocksidePalette(dark: dark).plate.setFill()
        NSBezierPath(roundedRect: view.bounds, xRadius: 15, yRadius: 15).fill()
        view.displayIgnoringOpacity(view.bounds, in: context)
    }
    NSGraphicsContext.restoreGraphicsState()
    return image
}

private func write(_ image: NSBitmapImageRep, name: String, to directory: URL) throws {
    let file = directory.appendingPathComponent("spark-\(name).png")
    try image.representation(using: .png, properties: [:])!.write(to: file)
    print("render \(file.path) \(image.pixelsWide)x\(image.pixelsHigh)")
}

private func sameAccountPixels(_ original: NSBitmapImageRep, _ withSpark: NSBitmapImageRep) -> Bool {
    let scale = 4
    let bytesInAccountArea = (original.pixelsWide - 15 * scale) * 4
    let originalData = original.bitmapData!
    let sparkData = withSpark.bitmapData!
    return (0..<original.pixelsHigh).allSatisfy { row in
        memcmp(originalData + row * original.bytesPerRow, sparkData + row * withSpark.bytesPerRow,
               bytesInAccountArea) == 0
    }
}

@MainActor
private func checkRendering(busy: SparkStatus, eight: SparkStatus, offline: SparkStatus, in directory: URL) throws {
    _ = NSApplication.shared
    precondition(BubblePanel.AccountIcon.images[.spark] != nil, "The Spark bolt asset did not load")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let now = Date()
    let accounts: [(String, UsageReading.Provider, Double)] = [
        ("Claude", .claude, 100), ("Work", .feed(colorHex: "#D9923F"), 37),
        ("Studio", .feed(colorHex: "#42AD8C"), 40), ("Codex", .codex, 38), ("Antigravity", .gemini, 100)
    ]
    let readings = accounts.map { name, provider, used in
        UsageReading(label: name, provider: provider, duration: 7 * 86400, used: used,
                     resetsAt: now + 5 * 86400, observedAt: now, stateIsOK: true,
                     account: name, isWeekly: true)
    }
    let stages: [(DockStage, String, CGFloat, CGFloat)] = [
        (.normal, "normal", 650, 100), (.compact, "compact", 355, 54), (.pinched, "pinched", 92, 12)
    ]
    for (dark, scheme) in [(true, "dark"), (false, "light")] {
        for (stage, name, available, addedWidth) in stages {
            let dock = DockLocation(frame: NSRect(x: available + 12, y: 4, width: 400, height: 50),
                                    orientation: .bottom, screenFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                    backingScale: 2)
            let placement = BubblePanel.placement(at: dock, previous: nil, readings: readings, hasSpark: true)
            let original = BubblePanel.placement(at: dock, previous: nil, readings: readings)
            precondition(placement.stage == stage, "\(available)pt should select \(stage), got \(placement.stage)")
            precondition(placement.frame.width == original.frame.width + addedWidth,
                         "\(stage) did not reserve the expected width for Spark")
            let meters = UsageMetersView(frame: NSRect(origin: .zero, size: placement.frame.size))
            meters.theme = .ticks
            meters.stage = placement.stage
            meters.now = now
            meters.readings = readings
            if stage != .pinched {
                let speeds = [true, false].map { hasSpeed -> NSBitmapImageRep in
                    meters.spark = sparkStatus(reachable: false, tps: hasSpeed ? 15.8 : nil, running: 2,
                                               lanesTotal: 4, lanesOurs: 2)
                    return render(meters, dark: dark)
                }
                check(speeds[0].tiffRepresentation != speeds[1].tiffRepresentation,
                      "Offline \(name) bubble keeps an older Ladder's cached reading, as the hover card does (\(scheme))")
            }
            meters.spark = busy
            let image = render(meters, dark: dark)
            if stage == .normal {
                meters.spark = nil
                meters.frame = NSRect(origin: .zero, size: original.frame.size)
                precondition(sameAccountPixels(render(meters, dark: dark), image),
                             "Spark changed the existing account pixels in \(scheme) mode")
            }
            try write(image, name: "\(name)-\(scheme)", to: directory)
        }

        // At the shortest Dock the compact bolt sits wholly above the speed readout.
        // Just under the width the normal cells need at 32 points, so the Dock selects the compact stage.
        let normalNeed = BubblePanel.normalLayout(height: 32, count: BubblePanel.groups(readings).count + 1).width
        let shortDock = DockLocation(frame: NSRect(x: normalNeed.rounded(.down) + 11, y: 4, width: 400, height: 32),
                                     orientation: .bottom,
                                     screenFrame: NSRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2)
        let shortPlacement = BubblePanel.placement(at: shortDock, previous: nil, readings: readings, hasSpark: true)
        let shortMeters = UsageMetersView(frame: NSRect(origin: .zero, size: shortPlacement.frame.size))
        shortMeters.theme = .ticks
        shortMeters.stage = shortPlacement.stage
        shortMeters.now = now
        shortMeters.readings = readings
        shortMeters.spark = busy
        let shortImage = render(shortMeters, dark: dark)
        try write(shortImage, name: "compact-32-\(scheme)", to: directory)
        // Ink rows in the Spark cell's middle columns, grouped into runs: bolt, speed, unit and lanes stay apart.
        let center = shortImage.pixelsWide - 28 * 4
        var runs = 0
        var inRun = false
        for y in 0..<shortImage.pixelsHigh {
            let background = shortImage.colorAt(x: shortImage.pixelsWide - 3 * 4, y: y)!.usingColorSpace(.sRGB)!
            let inked = ((center - 6 * 4)..<(center + 6 * 4)).contains { x in
                let c = shortImage.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                return abs(c.redComponent - background.redComponent) + abs(c.greenComponent - background.greenComponent)
                    + abs(c.blueComponent - background.blueComponent) > 0.3
            }
            if inked && !inRun { runs += 1 }
            inRun = inked
        }
        check(shortPlacement.stage == .compact, "A 32pt Dock just under the normal width selects the compact stage, got \(shortPlacement.stage)")
        check(runs == 4, "32pt compact Spark keeps bolt, speed, unit and lanes apart (\(scheme)), found \(runs) rows of ink")
        let sparkGreen = DocksidePalette(dark: dark).spark.usingColorSpace(.sRGB)!
        check(sparkGreen.greenComponent > sparkGreen.redComponent && sparkGreen.greenComponent > sparkGreen.blueComponent,
              "Spark accent is NVIDIA green (\(scheme))")

        let hover = HoverCardPanel()
        let samples = (0..<5).map {
            SparkSample(at: now.addingTimeInterval(Double($0 - 4) * 12), value: Double($0 + 9))
        }
        hover.card.now = now
        hover.update([readings[3]], spark: eight, sparkSamples: samples)
        let size = hover.size(maxWidth: 800, maxHeight: 600)
        let image = render(hover.card, dark: dark)
        try write(image, name: "hover-\(scheme)", to: directory)
        let info = hover.card.accessibilityValue() as? String ?? ""
        check(info.contains(model) && info.contains("8") && info.contains("last 15 minutes") && DocksideSettings.sparkHistoryDefault == 15,
              "Spark overlay exposes model, occupancy and its minute history (\(scheme))")
        hover.card.sparkMinutes = 120
        hover.update([readings[3]], spark: eight, sparkSamples: samples)
        check((hover.card.accessibilityValue() as? String ?? "").contains("last 2 hours"),
              "Spark overlay follows the Spark History setting (\(scheme))")
        hover.card.sparkMinutes = DocksideSettings.sparkHistoryDefault
        hover.update([readings[3]], spark: eight, sparkSamples: samples)
        hover.update([readings[3]], spark: eight, sparkSamples: [])
        check(render(hover.card, dark: dark).tiffRepresentation != image.tiffRepresentation,
              "Spark poll samples appear in the actual chart (\(scheme))")
        let crowd = (0..<24).map { index in
            UsageReading(label: "Seat \(index)", provider: .codex, duration: 7 * 86400, used: 40,
                         resetsAt: now + 5 * 86400, observedAt: now, stateIsOK: true,
                         account: "seat\(index)", isWeekly: true)
        }
        hover.update(crowd, spark: offline, sparkSamples: samples)
        let fitted = hover.size(maxWidth: 800, maxHeight: 600)
        check(fitted.height == 600 && hover.card.frame.height > 600 && size.height < fitted.height,
              "Crowded overlay scrolls while keeping every account and Spark available (\(scheme))")
        let offlineInfo = hover.card.accessibilityValue() as? String ?? ""
        check(offlineInfo.contains("offline") && offlineInfo.contains("Seat 23"),
              "Crowded overlay retains offline Spark and the final account (\(scheme))")
    }
}

extension BubblePanel {
    fileprivate var checkCard: UsageOverlayView { hoverCard.card }
    fileprivate var checkRefresh: Timer? { sparkStaleTimer }
    fileprivate func checkShowHoverCard() { showHoverCard() }
    fileprivate func checkNextRefresh(after now: Date) -> Date? { nextSparkRefresh(after: now) }
}

private func amberCount(_ image: NSBitmapImageRep, _ color: NSColor, in region: NSRect) -> Int {
    let expected = color.usingColorSpace(.sRGB)!
    var count = 0
    // Whole sheets are scanned, so each distinct pixel value is converted once.
    var matches: [UInt32: Bool] = [:]
    let data = image.bitmapData!
    for y in Int(region.minY * 4)..<min(image.pixelsHigh, Int(region.maxY * 4)) {
        for x in Int(region.minX * 4)..<min(image.pixelsWide, Int(region.maxX * 4)) {
            let pixel = UnsafeRawPointer(data + y * image.bytesPerRow + x * 4).loadUnaligned(as: UInt32.self)
            if matches[pixel] == nil {
                let c = image.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                matches[pixel] = abs(c.redComponent - expected.redComponent)
                    + abs(c.greenComponent - expected.greenComponent) + abs(c.blueComponent - expected.blueComponent) < 0.12
            }
            if matches[pixel]! { count += 1 }
        }
    }
    return count
}

/// The paths that start at the network: which replies are averaged, what a change of endpoint or measurement does to
/// the chart, and redraws that no poll drives.
@MainActor
private func checkSourcesAndRedraws(url: URL, session: URLSession?, in directory: URL) async throws {
    let base = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    func stamp(_ offset: TimeInterval) -> String { UsageDate.format(base.addingTimeInterval(offset)) }
    func reply(_ spark: [String: Any]) -> Reply {
        let data = try! JSONSerialization.data(withJSONObject: ["accounts": [], "spark": spark])
        return .http(200, String(decoding: data, as: UTF8.self))
    }
    func common(_ offset: TimeInterval, tps: Double, tpsAt: TimeInterval?) -> [String: Any] {
        var spark: [String: Any] = ["reachable": true, "models": [model], "tps": tps, "running": 2, "waiting": 0,
                                    "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(offset)]
        if let tpsAt { spark["tps_at"] = stamp(tpsAt) }
        return spark
    }
    func native(_ decode: Double, at offset: TimeInterval) -> Reply {
        reply(common(offset, tps: decode, tpsAt: offset).merging([
            "decode_tps": decode, "prefill_tps": 0, "phase": "decoding", "decode_at": stamp(offset),
            "active_avg_tps": decode, "active_samples": 1, "active_window_s": 3600, "last_active_avg_tps": decode,
            "last_active_at": stamp(offset)
        ]) { _, new in new })
    }
    /// Legacy health on a current Ladder: every contract key is there, each explicitly null, beside a cached speed.
    func explicitNulls(at offset: TimeInterval) -> Reply {
        var spark = common(offset, tps: 40, tpsAt: -5)
        for key in ["decode_tps", "prefill_tps", "phase", "decode_at", "lane_tps", "active_avg_tps",
                    "active_avg_lane_tps", "last_active_avg_tps", "last_active_avg_lane_tps", "last_active_at",
                    "clean_avg_tps", "clean_samples", "mixed_avg_tps", "mixed_samples", "last_clean_avg_tps"] {
            spark[key] = NSNull()
        }
        spark["active_samples"] = 0
        spark["active_window_s"] = 3600
        return reply(spark)
    }
    func older(_ tps: Double, tpsAt: TimeInterval?, at offset: TimeInterval) -> Reply {
        reply(common(offset, tps: tps, tpsAt: tpsAt))
    }

    let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { panel.stop() }
    var status: SparkStatus?
    func poll(_ next: Reply) async {
        SparkFixture.reply = next
        status = SparkStatus.updated(after: await UsageClient.fetchSpark(from: url, session: session), previous: status)
        panel.updateSpark(status)
    }
    var plotted: [Double] { panel.checkCard.sparkSamples.compactMap { $0.value } }

    for offset in [0.0, 1, 2] { await poll(explicitNulls(at: offset)) }
    check(plotted.isEmpty && status?.headline(plottedAverage: 40) == nil,
          "Repeated explicit-null replies average nothing: \(plotted)")
    let cache = FeedCache(file: directory.appendingPathComponent("spark-check-feed.json"))
    _ = cache.save(accounts: [], spark: status, for: url)
    let restored = cache.load(for: url)?.spark
    check(restored?.hasActiveDecodeFields == true && restored?.headline(plottedAverage: 40) == nil,
          "The feed cache keeps explicit nulls apart from an older Ladder's missing keys")
    try? FileManager.default.removeItem(at: cache.file)

    for offset in [3.0, 4, 5] { await poll(older(40, tpsAt: 3, at: offset)) }
    check(plotted == [40], "An older Ladder's cached speed counts once however often it is polled: \(plotted)")
    await poll(older(60, tpsAt: 6, at: 6))
    let spoken = panel.checkCard.accessibilityValue() as? String ?? ""
    check(plotted == [40, 60] && spoken.contains("50.0 tokens per second, avg while running"),
          "Distinct timestamped readings are averaged: \(plotted)")
    await poll(.disconnect)
    let offlineWords = [panel.contentView!.accessibilityValue() as? String ?? "",
                        panel.checkCard.accessibilityValue() as? String ?? ""]
    check(offlineWords.allSatisfy { $0.contains("50.0 tokens per second last, avg while running") },
          "An offline older Ladder shows the same cached figure on the Dock and the hover card: \(offlineWords)")

    await poll(native(66, at: 7))
    check(plotted == [66], "Switching from an older Ladder's speed to native decoding restarts the chart: \(plotted)")
    await poll(native(70, at: 8))
    await poll(.disconnect)
    check(plotted == [66, 70], "A lost connection keeps the chart: \(plotted)")
    await poll(explicitNulls(at: 9))
    check(plotted.isEmpty, "Switching from native to legacy health clears the native samples: \(plotted)")
    await poll(native(72, at: 10))
    await poll(older(55, tpsAt: 0, at: 11))
    check(plotted == [55], "Switching from native to an older Ladder clears the native samples: \(plotted)")

    let untimed = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { untimed.stop() }
    for offset in [0.0, 1, 2] {
        SparkFixture.reply = older(40, tpsAt: nil, at: offset)
        untimed.updateSpark(await UsageClient.fetchSpark(from: url, session: session))
    }
    check(untimed.checkCard.sparkSamples.compactMap { $0.value }.isEmpty,
          "A speed with no timestamp of its own is never averaged")

    // Native decoding, then an older Ladder's idle reply with no speed: nothing measured the other way comes along.
    func olderIdle(at offset: TimeInterval) -> Reply {
        var spark = common(offset, tps: 0, tpsAt: nil)
        spark["tps"] = nil
        spark["running"] = 0
        return reply(spark)
    }
    await poll(native(40, at: 12))
    await poll(olderIdle(at: 13))
    let afterSwitch = panel.checkCard.accessibilityValue() as? String ?? ""
    check(status?.tps == nil && status?.tpsAt == nil && status?.headline() == nil && plotted.isEmpty
          && !afterSwitch.contains("40.0"),
          "An older idle reply takes no speed over from native decoding: \(afterSwitch)")
    await poll(native(41, at: 14))
    await poll(reply(["reachable": false, "models": [model], "checked_at": stamp(15)]))
    check(status?.reachable == false && status?.stateText(at: Date()) == "offline", "An unreachable reply reads offline")
    await poll(.http(503, ""))
    let staleWords = panel.checkCard.accessibilityValue() as? String ?? ""
    check(status?.stateText(at: Date()) == "stale" && status?.bubbleStateText(at: Date()).hasPrefix("stale · ") == true
          && staleWords.contains("Spark stale") && !staleWords.contains("offline"),
          "A failed usage fetch reads stale, not offline: \(staleWords)")
    let kept = try JSONDecoder().decode(SparkStatus.self, from: JSONEncoder().encode(status!))
    check(kept.stateText(at: Date()) == "stale", "The stale mark survives the feed cache")
    await poll(olderIdle(at: 16))
    check(status?.tps == nil, "A speed kept through failed polls is still not carried into another measurement")

    // The 12-second total deadline ends a reply that keeps trickling.
    if session == nil {
        SparkFixture.reply = .trickle
        let started = ContinuousClock.now
        let late = await UsageClient.fetchSpark(from: url)
        let took = ContinuousClock.now - started
        check(late == nil && took > .seconds(11) && took < .seconds(15),
              "A trickling usage reply fails at the 12-second total deadline: \(took)")
    } else {
        print("SKIP The trickle deadline needs the loopback fixture")
    }

    // A change of endpoint restarts the chart, including the switches that publish no empty status in between.
    if session == nil {
        let defaults = FixtureDefaults()
        defaults.feedURL = url
        let other = URL(string: url.absoluteString + "?source=b")!
        let switching = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { switching.stop() }
        var published: SparkStatus?
        var emptied = 0
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("spark-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let poller = UsagePoller(defaults: defaults, claudeCacheDirectory: work.appendingPathComponent("claude"),
                                 feedCacheURL: work.appendingPathComponent("last-feed.json"),
                                 codexPath: "/nonexistent/codex", antigravityPath: "/nonexistent/agy",
                                 onSpark: { next in
                                     published = next
                                     if next == nil { emptied += 1 }
                                     switching.updateSpark(next)
                                 }, onReadings: { _ in })
        defer { poller.stop() }
        func wait(for source: URL) async {
            let deadline = ContinuousClock.now + .seconds(12)
            while published?.source != source.absoluteString, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        var samples: [Double] { switching.checkCard.sparkSamples.compactMap { $0.value } }
        SparkFixture.reply = native(66, at: 0)
        poller.start()
        await wait(for: url)
        check(samples == [66], "The usage feed's Spark readings are plotted: \(samples)")
        SparkFixture.reply = native(30, at: 1)
        defaults.sparkURL = other
        poller.reloadSettings()
        await wait(for: other)
        check(samples == [30], "A separate Spark endpoint starts its own chart: \(samples)")
        let before = emptied
        defaults.sparkURL = nil
        poller.reloadSettings()
        check(emptied == before && published?.source == url.absoluteString && samples == [66],
              "Returning to the usage feed drops the other endpoint's samples without blanking: \(samples)")
    } else {
        print("SKIP Endpoint switching needs the loopback fixture")
    }

    // Labels that count minutes redraw at the next minute however old they are.
    let minutes = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { minutes.stop() }
    let minuteDock = DockLocation(frame: NSRect(x: -30000, y: -30000, width: 480, height: 50), orientation: .bottom,
                                  screenFrame: NSRect(x: -31000, y: -31000, width: 1920, height: 2000), backingScale: 2)
    let clockNow = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let longOffline: [String: Any] = [
        "reachable": false, "models": [model], "decode_tps": NSNull(), "last_active_avg_tps": 60.0,
        "last_active_at": UsageDate.format(clockNow.addingTimeInterval(-10_805)),
        "checked_at": UsageDate.format(clockNow.addingTimeInterval(-7_230))
    ]
    minutes.updateSpark(try JSONDecoder().decode(SparkStatus.self,
                                                 from: JSONSerialization.data(withJSONObject: longOffline)))
    minutes.place(leftOf: minuteDock)
    minutes.checkShowHoverCard()
    let wait = minutes.checkNextRefresh(after: clockNow)?.timeIntervalSince(clockNow) ?? -1
    check(wait > 28 && wait <= 30, "\"Checked 120 min ago\" is redrawn at the next minute, not the next hour: \(wait) s")

    // No poll arrives in this window: the panel redraws itself as an age ticks over and a sample leaves the chart.
    let visible = BubblePanel(usageHistory: UsageHistory(file: nil))
    let aging = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer {
        visible.stop()
        aging.stop()
    }
    // Placed far off every screen, so the panels count as visible without appearing anywhere.
    let dock = DockLocation(frame: NSRect(x: -30000, y: -30000, width: 480, height: 50), orientation: .bottom,
                            screenFrame: NSRect(x: -31000, y: -31000, width: 1920, height: 1080), backingScale: 2)
    let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    func decoded(_ object: [String: Any]) -> SparkStatus {
        try! JSONDecoder().decode(SparkStatus.self, from: JSONSerialization.data(withJSONObject: object))
    }
    aging.updateSpark(decoded(["reachable": false, "models": [model], "decode_tps": NSNull(),
                               "last_active_avg_tps": 60.0,
                               "last_active_at": UsageDate.format(now.addingTimeInterval(-58))]))
    aging.place(leftOf: dock)
    visible.setSparkDisplay(lanes: 0, historyMinutes: 15)
    for (age, tps) in [(897.0, 40.0), (5, 60)] {
        let at = now.addingTimeInterval(-age), time = UsageDate.format(at)
        visible.updateSpark(decoded(["reachable": true, "models": [model], "tps": tps, "tps_at": time,
                                     "checked_at": time, "running": 2, "waiting": 0]), at: at)
    }
    visible.place(leftOf: dock)
    func words(_ panel: BubblePanel) -> [String] {
        [panel.contentView!.accessibilityValue() as? String ?? "", panel.checkCard.accessibilityValue() as? String ?? ""]
    }
    let agedBefore = words(aging), averagedBefore = words(visible)
    check(aging.isVisible && aging.checkRefresh?.isValid == true
          && agedBefore.allSatisfy { $0.contains(" s ago") },
          "A visible offline Spark has a redraw scheduled: \(agedBefore)")
    try await Task.sleep(for: .seconds(5))
    check(words(aging).allSatisfy { $0.contains("last average 1 min ago") },
          "An offline age moves on with no poll: \(words(aging))")
    check(averagedBefore.allSatisfy { $0.contains("50.0 tokens per second") }
          && words(visible).allSatisfy { $0.contains("60.0 tokens per second") && !$0.contains("50.0") },
          "The plotted average is recomputed when a sample leaves the window: \(words(visible))")
}

extension UsagePoller {
    fileprivate var checkFeedTimer: Timer? { feedTimer }
}

/// Replies taken from the fixture to the panel: what hiding Spark keeps, which nulls a Ladder means, what a reply with
/// no time or a failed fetch leaves to count, and where the line breaks.
@MainActor
private func checkResetsNullsAndCounts(url: URL, session: URLSession?, in directory: URL) async throws {
    let base = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    func stamp(_ offset: TimeInterval) -> String { UsageDate.format(base.addingTimeInterval(offset)) }
    func reply(_ spark: [String: Any]) -> Reply {
        let data = try! JSONSerialization.data(withJSONObject: ["accounts": [], "spark": spark])
        return .http(200, String(decoding: data, as: UTF8.self))
    }
    func older(_ tps: Double, tpsAt: TimeInterval, running: Int, at offset: TimeInterval) -> Reply {
        reply(["reachable": true, "models": [model], "tps": tps, "tps_at": stamp(tpsAt), "running": running,
               "waiting": 0, "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(offset)])
    }
    func samples(_ panel: BubblePanel) -> [Double?] { panel.checkCard.sparkSamples.map { $0.value } }
    func plotted(_ panel: BubblePanel) -> [Double] { panel.checkCard.sparkSamples.compactMap { $0.value } }
    func words(_ panel: BubblePanel) -> [String] {
        [panel.contentView!.accessibilityValue() as? String ?? "", panel.checkCard.accessibilityValue() as? String ?? ""]
    }
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("spark-reset-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: work) }

    // A speed first seen with no lane running stays out of the average however Spark is hidden and shown.
    if session == nil {
        let defaults = FixtureDefaults()
        defaults.feedURL = url
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        var published: SparkStatus?
        func makePoller(for panel: BubblePanel) -> UsagePoller {
            UsagePoller(defaults: defaults, claudeCacheDirectory: work.appendingPathComponent("claude"),
                        feedCacheURL: work.appendingPathComponent("last-feed.json"),
                        codexPath: "/nonexistent/codex", antigravityPath: "/nonexistent/agy",
                        onSpark: { next in
                            published = next
                            panel.updateSpark(next)
                        }, onReadings: { _ in })
        }
        func finishFeed(_ poller: UsagePoller, replacing previous: Timer?) async {
            let deadline = ContinuousClock.now + .seconds(12)
            while ContinuousClock.now < deadline {
                if let timer = poller.checkFeedTimer, timer !== previous, timer.isValid { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            preconditionFailure("The feed poll did not finish")
        }
        let poller = makePoller(for: panel)
        defer { poller.stop() }
        func feed(_ next: Reply) async {
            SparkFixture.reply = next
            let previous = poller.checkFeedTimer
            previous?.fire()
            await finishFeed(poller, replacing: previous)
        }
        SparkFixture.reply = older(40, tpsAt: -20, running: 0, at: -15)
        poller.start()
        await finishFeed(poller, replacing: nil)
        await feed(older(40, tpsAt: -20, running: 1, at: 0))
        check(plotted(panel).isEmpty && published?.isLiveDecoding(at: Date()) == false,
              "The same speed time with a lane now running is neither plotted nor live: \(samples(panel))")
        defaults.sparkShown = false
        poller.reloadSettings()
        check(published == nil && plotted(panel).isEmpty, "Hiding Spark clears the cell")
        defaults.sparkShown = true
        poller.reloadSettings()
        check(published != nil && plotted(panel).isEmpty && published?.isLiveDecoding(at: Date()) == false,
              "Showing Spark again does not accept the speed first seen idle: \(samples(panel)) \(words(panel))")
        await feed(older(80, tpsAt: 1, running: 1, at: 1))
        check(plotted(panel) == [80] && words(panel).allSatisfy { $0.contains("80.0 tokens per second") },
              "A fresh speed after the reset averages alone: \(samples(panel)) \(words(panel))")
        await feed(older(30, tpsAt: 2, running: 0, at: 2))
        let dated = published?.headline(plottedAverage: 80)
        check(dated?.source == .plottedAverage && dated?.at == base.addingTimeInterval(1),
              "The plotted average is dated from its accepted sample, not a later idle speed: \(String(describing: dated))")
        await feed(older(30, tpsAt: 2, running: 1, at: 3))
        poller.stop()

        let restarted = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { restarted.stop() }
        let again = makePoller(for: restarted)
        defer { again.stop() }
        published = nil
        again.start()
        check(published?.tps == 30 && published?.isLiveDecoding(at: Date()) == false && plotted(restarted).isEmpty,
              "The feed cache remembers which speed was seen idle: \(samples(restarted))")
        await finishFeed(again, replacing: nil)
        check(plotted(restarted).isEmpty, "Nor does the next poll after a restart accept it: \(samples(restarted))")
    } else {
        print("SKIP The shared feed reset needs the loopback fixture")
    }

    // The same with a separate Spark endpoint, whose poller stops when Spark is hidden.
    do {
        let defaults = FixtureDefaults()
        defaults.sparkURL = url
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        var published: SparkStatus?
        let poller = SparkPoller(defaults: defaults, session: session) {
            published = $0
            panel.updateSpark($0)
        }
        defer { poller.stop() }
        SparkFixture.reply = older(40, tpsAt: -20, running: 0, at: -15)
        poller.start()
        var timer = await waitForPoll(poller)
        func next(_ reply: Reply) async {
            SparkFixture.reply = reply
            timer.fire()
            timer = await waitForPoll(poller, replacing: timer)
        }
        await next(older(40, tpsAt: -20, running: 1, at: 0))
        poller.stop()
        panel.updateSpark(nil)
        published = nil
        poller.start()
        timer = await waitForPoll(poller)
        check(published?.tps == 40 && published?.isLiveDecoding(at: Date()) == false && plotted(panel).isEmpty,
              "A restarted Spark poller still rejects the speed first seen idle: \(samples(panel))")
        await next(older(80, tpsAt: 1, running: 1, at: 1))
        check(plotted(panel) == [80], "A restarted Spark poller averages the fresh speed alone: \(samples(panel))")
    }

    // Everything below polls one endpoint through the same merge the pollers use.
    var status: SparkStatus?
    func poll(_ next: Reply, into panel: BubblePanel) async {
        SparkFixture.reply = next
        status = SparkStatus.updated(after: await UsageClient.fetchSpark(from: url, session: session), previous: status)
        panel.updateSpark(status)
    }
    let speedKeys = ["decode_tps", "prefill_tps", "phase", "decode_at", "lane_tps", "active_avg_tps",
                     "active_avg_lane_tps", "last_active_avg_tps", "last_active_avg_lane_tps", "last_active_at",
                     "clean_avg_tps", "clean_avg_lane_tps", "clean_samples", "mixed_avg_tps", "mixed_samples",
                     "last_clean_avg_tps", "last_clean_at"]
    /// A current Ladder's reply with every contract key, null unless `values` says otherwise.
    func ladder(_ values: [String: Any], at offset: TimeInterval) -> Reply {
        var spark: [String: Any] = ["reachable": true, "models": [model], "tps": NSNull(), "running": 0, "waiting": 0,
                                    "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(offset),
                                    "active_samples": 0, "active_window_s": 3600]
        for key in speedKeys { spark[key] = NSNull() }
        return reply(spark.merging(values) { _, new in new })
    }
    func decoding(at offset: TimeInterval) -> Reply {
        ladder(["tps": 71.0, "tps_at": stamp(offset), "running": 3, "waiting": 2, "decode_tps": 71.0, "prefill_tps": 0,
                "phase": "decoding", "decode_at": stamp(offset), "active_avg_tps": 71.0, "active_samples": 4,
                "last_active_avg_tps": 71.0, "last_active_at": stamp(offset), "clean_avg_tps": 71.0,
                "clean_samples": 4, "last_clean_avg_tps": 71.0, "last_clean_at": stamp(offset)], at: offset)
    }

    // A current Ladder's explicit nulls are its answer: nothing from before the mode switch comes back.
    do {
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        status = nil
        await poll(decoding(at: 0), into: panel)
        await poll(ladder(["reachable": false], at: 1), into: panel)
        check(status?.headline() == nil && status?.tps == nil && words(panel).allSatisfy { !$0.contains("71.0") },
              "Legacy health with failing metrics shows no average from native decoding: \(words(panel))")
        await poll(.disconnect, into: panel)
        check(status?.headline() == nil && status?.tps == nil, "A failed fetch after it restores nothing")
        status = try JSONDecoder().decode(SparkStatus.self, from: JSONEncoder().encode(status!))
        status?.source = url.absoluteString
        await poll(reply(["reachable": false, "models": [model], "checked_at": stamp(2)]), into: panel)
        check(status?.headline() == nil, "Nor do the cache and a partial reply after it")
        await poll(decoding(at: 3), into: panel)
        await poll(reply(["reachable": false, "models": [model], "checked_at": stamp(4)]), into: panel)
        check(status?.headline()?.value == 71, "A reply that leaves the averages out still keeps them")
    }

    // A native average with no live rates is still a native speed.
    do {
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        status = nil
        await poll(older(55, tpsAt: 0, running: 2, at: 0), into: panel)
        let resting = ladder(["tps": 71.0, "tps_at": stamp(1), "active_avg_tps": 71.0, "active_samples": 4,
                              "last_active_avg_tps": 71.0, "last_active_at": stamp(1)], at: 1)
        await poll(resting, into: panel)
        check(status?.measurement(at: Date()) == .native && plotted(panel).isEmpty,
              "An average without live rates restarts an older Ladder's chart: \(samples(panel))")
        await poll(reply(["reachable": true, "models": [model], "running": 0, "waiting": 0,
                          "checked_at": stamp(2)]), into: panel)
        check(status?.tps == nil && status?.headline() == nil,
              "An older idle reply takes no speed from an average-only native reading: \(String(describing: status?.tps))")
    }

    /// The zoomed card's lane area, saved to look at, and whether anything there is lit or queued.
    func zoomLanes(_ panel: BubblePanel, name: String) throws -> (lit: Int, queued: Bool) {
        let card = panel.checkCard
        card.now = Date()
        card.frame.size = card.fit(maxWidth: 644)
        try write(render(card, dark: true), name: "\(name)-overview", to: directory)
        card.zoomTo(.spark)
        card.frame.size = card.fit(maxWidth: 644)
        let image = render(card, dark: true)
        try write(image, name: "\(name)-zoom", to: directory)
        let chart = card.zoomChart(.spark)
        // One row of lane boxes and the queue row under it.
        let region = NSRect(x: UsageOverlayView.padding, y: chart.maxY + 38, width: UsageOverlayView.zoomLeft, height: 68)
        let lit = amberCount(image, DocksidePalette(dark: true).spark, in: region)
        let queued = card.drawnQueue != nil
        card.exitZoom()
        return (lit, queued)
    }
    func unknownCounts(_ panel: BubblePanel) -> Bool {
        guard let shown = status?.normalized(at: Date()) else { return false }
        let lanes = SparkLanes(shown, setting: 0)
        return lanes.lit == 0 && lanes.extraWaiting == 0 && lanes.busyText == "--" && lanes.queuedText == "--"
            && words(panel).allSatisfy { !$0.contains("waiting") && !$0.contains("of 4 busy,") }
    }

    // A reply with no time of its own shows no occupancy and no queue.
    for (name, spark) in [
        ("undated-native", ["reachable": true, "models": [model], "running": 2, "waiting": 3, "lanes_total": 4,
                            "decode_tps": 66.0, "prefill_tps": 500.0, "phase": "mixed",
                            "waiting_prompt_tokens": 9000] as [String: Any]),
        ("undated-older", ["reachable": true, "models": [model], "tps": 40.0, "running": 2, "waiting": 3,
                           "lanes_total": 4] as [String: Any])
    ] {
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        status = nil
        await poll(reply(spark), into: panel)
        let zoom = try zoomLanes(panel, name: name)
        check(unknownCounts(panel) && zoom.lit == 0 && !zoom.queued && status?.stateText(at: Date()) == "-- of 4 busy"
              && words(panel).allSatisfy { !$0.localizedCaseInsensitiveContains("prefill") },
              "An undated reply lights no lane and queues nothing (\(name)): \(words(panel))")
    }

    // After a failed fetch the counts are unavailable, not zero.
    do {
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        status = nil
        await poll(decoding(at: 0), into: panel)
        let busy = try zoomLanes(panel, name: "busy")
        check(busy.lit > 0 && busy.queued && SparkLanes(status!, setting: 0).busyText == "3/4"
              && SparkLanes(status!, setting: 0).queuedText == "2", "A current reading counts its lanes and queue")
        await poll(.disconnect, into: panel)
        let lost = try zoomLanes(panel, name: "lost")
        check(unknownCounts(panel) && lost.lit == 0 && !lost.queued && status?.stateText(at: Date()) == "stale",
              "A failed fetch after a busy reading dashes the counts: \(words(panel))")
    }

    // A zero or missing speed between two readings breaks the line, and repeats add nothing.
    do {
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        status = nil
        for next in [older(40, tpsAt: -30, running: 1, at: -30), older(40, tpsAt: -30, running: 1, at: -29),
                     older(0, tpsAt: -15, running: 1, at: -15), older(60, tpsAt: 0, running: 1, at: 0),
                     older(60, tpsAt: 0, running: 1, at: 1)] {
            await poll(next, into: panel)
        }
        check(samples(panel) == [40, nil, 60], "A zero speed with a lane running is a gap: \(samples(panel))")
        let card = panel.checkCard
        card.now = base
        card.sparkMinutes = 30
        card.zoomTo(.spark)
        card.frame.size = card.fit(maxWidth: 644)
        let chart = card.zoomChart(.spark)
        let right = chart.maxX - 10
        let tip = card.scrubLines(at: NSPoint(x: right - (right - chart.minX - 34) * 15 / 1800, y: chart.midY))
        check(tip.contains("No speed reading"), "Hovering the zero speed shows no neighbour: \(tip)")
    }
}

/// Green and amber pixels in one column, as points from the top of the image.
private func layerRows(_ image: NSBitmapImageRep, column: CGFloat, in rows: ClosedRange<CGFloat>)
    -> (amber: [CGFloat], green: [CGFloat]) {
    let scale = CGFloat(image.pixelsWide) / image.size.width
    var amber: [CGFloat] = [], green: [CGFloat] = []
    let px = min(image.pixelsWide - 1, max(0, Int(column * scale)))
    let yMin = max(0, Int(rows.lowerBound * scale))
    let yMax = min(image.pixelsHigh, Int(rows.upperBound * scale))
    guard yMax > yMin else { return (amber, green) }
    for y in yMin..<yMax {
        let c = image.colorAt(x: px, y: y)!.usingColorSpace(.sRGB)!
        if c.redComponent - c.greenComponent > 0.03, c.redComponent - c.blueComponent > 0.12 {
            amber.append(CGFloat(y) / scale)
        } else if c.greenComponent - c.redComponent > 0.02, c.greenComponent - c.blueComponent > 0.05 {
            green.append(CGFloat(y) / scale)
        }
    }
    return (amber, green)
}

@MainActor
private func checkDecodeChart(
    native: (TimeInterval, Int, Int, Double?, Double?, Double?, String?, Double?, Double?, TimeInterval?, [String: Any])
        -> SparkStatus,
    split: (Double?, Double?, Double?, Int?, Double?, TimeInterval, Int?) -> [String: Any],
    at: (TimeInterval) -> Date
) throws {
    func reading(_ offset: TimeInterval, decode: Double, prefill: Double, phase: String,
                 split values: [String: Any] = [:]) -> SparkStatus {
        native(offset, 4, 0, 66, decode, prefill, phase, 60, 60, nil, values)
    }
    let measured = split(108.7, 29.9, 675.6, 35, 108.7, 0, nil)
    func near(_ value: Double, _ expected: Double, _ slack: Double = 0.001) -> Bool { abs(value - expected) <= slack }

    // Buffering: decoding is a point; busy, idle, offline and a new source break the line.
    let buffer = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { buffer.stop() }
    buffer.checkCard.now = at(0)
    buffer.updateSpark(reading(-60, decode: 108.7, prefill: 0, phase: "decoding", split: measured), at: at(-60))
    buffer.updateSpark(reading(-45, decode: 29.9, prefill: 675.6, phase: "mixed", split: measured), at: at(-45))
    buffer.updateSpark(reading(-30, decode: 0, prefill: 675.6, phase: "prefilling", split: measured), at: at(-30))
    buffer.updateSpark(reading(-20, decode: 0, prefill: 0, phase: "idle", split: measured), at: at(-20))
    let last = reading(-10, decode: 100, prefill: 0, phase: "decoding", split: measured)
    buffer.updateSpark(last, at: at(-10))
    buffer.updateSpark(SparkStatus.updated(after: nil, previous: last, at: at(0)), at: at(0))
    let points = buffer.checkCard.sparkSamples.map(\.value)
    check(points == [108.7, 29.9, nil, nil, 100, nil],
          "Decoding and mixed are buffered at their decode speed; busy, idle and offline are gaps: \(points)")
    var moved = reading(0, decode: 40, prefill: 675.6, phase: "mixed", split: measured)
    moved.source = "http://elsewhere.invalid"
    buffer.updateSpark(moved, at: at(1))
    check(buffer.checkCard.sparkSamples.map(\.value) == [40], "A new source starts the chart over")

    for dark in [true, false] {
        let scheme = dark ? "dark" : "light"
        let palette = DocksidePalette(dark: dark)
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        func pixel(_ image: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) -> NSColor {
            let scale = CGFloat(image.pixelsWide) / image.size.width
            return image.colorAt(x: Int(x * scale), y: Int(y * scale))!.usingColorSpace(.sRGB)!
        }
        func isGreen(_ color: NSColor) -> Bool { color.greenComponent > color.redComponent + 0.1 }
        func amber(_ image: NSBitmapImageRep) -> Int {
            let whole = NSRect(origin: .zero, size: image.size)
            return amberCount(image, palette.amber, in: whole) + amberCount(image, palette.legible(palette.amber), in: whole)
        }
        func zoom(_ hover: HoverCardPanel) -> (image: NSBitmapImageRep, chart: NSRect) {
            hover.card.zoomTo(.spark)
            hover.card.frame.size = hover.card.fit(maxWidth: 644)
            return (render(hover.card, dark: dark), hover.card.zoomChart(.spark))
        }
        func sampleHover(_ samples: [SparkSample], status: SparkStatus, minutes: Int = 30,
                         threeColumn: Bool = false) -> HoverCardPanel {
            let hover = HoverCardPanel()
            hover.card.now = at(0)
            hover.card.sparkMinutes = minutes
            let readings: [UsageReading] = threeColumn ? [
                UsageReading(label: "Codex", provider: .codex, duration: 7 * 86400, used: 38,
                             resetsAt: at(5 * 86400), observedAt: at(0), stateIsOK: true, account: "Codex", isWeekly: true),
                UsageReading(label: "Claude", provider: .claude, duration: 7 * 86400, used: 52,
                             resetsAt: at(5 * 86400), observedAt: at(0), stateIsOK: true, account: "Claude", isWeekly: true)
            ] : []
            hover.update(readings, spark: status, sparkSamples: samples)
            _ = hover.size(maxWidth: 800, maxHeight: 700)
            return hover
        }
        func overviewPlot(_ hover: HoverCardPanel) -> NSRect {
            let tile = hover.card.layout(width: hover.card.bounds.width, at: at(0)).tiles.last!
            return NSRect(x: tile.minX + 10, y: tile.minY + 50, width: tile.width - 20, height: 60)
        }

        // Mixed traffic: one green decode series, no amber on the tile or the zoomed card.
        let now = reading(0, decode: 29.9, prefill: 675.6, phase: "mixed", split: measured)
        let steady = sampleHover((0..<20).map { SparkSample(at: at(Double($0 - 19) * 60), value: 29.9) }, status: now)
        let tileImage = render(steady.card, dark: dark)
        let (image, chart) = zoom(steady)
        try write(image, name: "chart-mixed-\(scheme)", to: directory)
        check(amber(tileImage) == 0 && amber(image) == 0,
              "Mixed traffic draws no amber on the tile or zoom (\(scheme)): \(amber(tileImage)) \(amber(image))")
        // The plot inside the chart: 34 left, 10 right, 16 above, 20 below; 40 tok/s tall here.
        let x0 = chart.minX + 34, x1 = chart.maxX - 10, y0 = chart.minY + 16, y1 = chart.maxY - 20
        func y(_ value: Double) -> CGFloat { y1 - (y1 - y0) * CGFloat(value / 40) }
        check(near(steady.card.sparkPeak(now: at(0)), 29.9), "The ceiling covers the decode peak")
        let column = layerRows(image, column: x1 - 100, in: y0...(y1 - 1))
        check(column.green.count > 40 && column.amber.isEmpty && abs((column.green.min() ?? 0) - y(29.9)) < 2
              && abs((column.green.max() ?? 0) - y1) < 2,
              "The zoom fills green from zero up to the decode speed (\(scheme)): \(column.green.min() ?? 0) \(y(29.9))")
        let figures = steady.card.sparkFigures(now: at(0))
        check(figures?.peak == 29.9 && figures?.low == 29.9 && figures?.last == 29.9, "Peak, low and last are decode speed")
        check(isGreen(pixel(image, x1, y(29.9))), "The latest dot sits on the decode line in green (\(scheme))")

        // The legend starts well clear of the axis unit.
        let busy = reading(0, decode: 0, prefill: 675.6, phase: "prefilling", split: measured)
        let crowdedCard = sampleHover([SparkSample(at: at(-120), value: 108.7), SparkSample(at: at(-60), value: 29.9)],
                                      status: busy)
        let crowded = zoom(crowdedCard)
        let paper = pixel(crowded.image, x0 + 60, y0 - 7)
        let firstLegend = stride(from: x0 + 40, to: x1, by: 0.25).first { x in
            stride(from: y0 - 11, to: y0 - 3, by: 0.25).contains { y in
                abs(pixel(crowded.image, x, y).redComponent - paper.redComponent) > 0.1
            }
        }
        check((firstLegend ?? 0) > x0 + 60, "The legend clears the tok/s label (\(scheme)): \(firstLegend ?? 0) \(x0)")
        let legend = crowdedCard.card.sparkLastLegend(busy, figures: crowdedCard.card.sparkFigures(now: at(0)),
                                                      live: false, now: at(0))
        check(legend == "last \(SparkStatus.speedString(29.9)) · Busy", "The legend names the last decode (\(scheme)): \(legend ?? "nil")")

        // The device column an age lands in on a 2x overview plot, and the green rows in one such column.
        func deviceColumn(_ plot: NSRect, age: Double) -> Int {
            Int(floor((plot.maxX - plot.width * age / 7200) * 2))
        }
        func greenRows(_ image: NSBitmapImageRep, _ plot: NSRect, column: Int) -> [CGFloat] {
            layerRows(image, column: (CGFloat(column) + 0.5) / 2, in: (plot.minY - 2)...(plot.maxY + 1)).green
        }

        // Two readings on one device pixel: one green bar from zero to the peak, never their sum.
        let collapsed = sampleHover([
            SparkSample(at: at(-615), value: nil),
            SparkSample(at: at(-608), value: 40),
            SparkSample(at: at(-604), value: 80),
            SparkSample(at: at(-585), value: nil)
        ], status: now, minutes: 120, threeColumn: true)
        let cPlot = overviewPlot(collapsed)
        let cImage = render(collapsed.card, dark: dark, scale: 2)
        let cColumn = deviceColumn(cPlot, age: 608)
        let cRows = greenRows(cImage, cPlot, column: cColumn)
        let cSides = [cColumn - 1, cColumn + 1].map { greenRows(cImage, cPlot, column: $0).count }
        let cTop = cPlot.maxY - cPlot.height * (80 / 92.0)
        check(cColumn == deviceColumn(cPlot, age: 604) && cSides == [0, 0]
              && abs((cRows.min() ?? -99) - cTop) <= 1.5 && abs((cRows.max() ?? -99) - cPlot.maxY) <= 1.5,
              "A collapsed column is one green peak bar (\(scheme)): \(cRows.min() ?? -1)...\(cRows.max() ?? -1) "
              + "\(cTop) sides=\(cSides)")

        // Readings closer than a stroke keep their own heights: the line never paints a low column up to its neighbor.
        let denseSamples = (0...8).map { SparkSample(at: at(Double($0) * 15 - 610), value: $0 % 2 == 0 ? 70 : 10) }
        let dense = sampleHover(denseSamples, status: now, minutes: 120, threeColumn: true)
        let dPlot = overviewPlot(dense)
        let dImage = render(dense.card, dark: dark, scale: 2)
        let dColumns = Dictionary(grouping: denseSamples) { deviceColumn(dPlot, age: at(0).timeIntervalSince($0.at)) }
        let lowColumns = dColumns.filter { $0.value.allSatisfy { $0.value == 10 } }.keys.sorted()
        let lowTops = lowColumns.map { greenRows(dImage, dPlot, column: $0).min() ?? -99 }
        let lowTop = dPlot.maxY - dPlot.height * (10 / 80.5)
        check(!lowColumns.isEmpty && lowTops.allSatisfy { abs($0 - lowTop) <= 1.5 },
              "Dense 70/10 readings leave the 10 tok/s columns at 10 (\(scheme)): \(lowTops) \(lowTop)")

        // Sharp zero ramps: only against a break, never at an open end, and never in the figures or tooltip.
        do {
            func plotColumn(_ hover: HoverCardPanel, age: Double, minutes: Double) -> [CGFloat] {
                let plot = overviewPlot(hover)
                let x = plot.maxX - plot.width * age / (minutes * 60)
                return layerRows(render(hover.card, dark: dark), column: x, in: (plot.minY - 2)...(plot.maxY + 2)).green
            }
            func run(_ ages: [Double], then tail: [Double] = [], status: SparkStatus) -> HoverCardPanel {
                let samples = ages.map { SparkSample(at: at(-$0), value: 80) }
                    + tail.map { SparkSample(at: at(-$0), value: nil) }
                return sampleHover(samples, status: status, minutes: 15)
            }
            let ending = [80.0, 65, 50, 35, 20]
            let open = plotColumn(run(ending, status: now), age: 16, minutes: 15)
            let ended = plotColumn(run(ending, then: [5], status: now), age: 16, minutes: 15)
            let lost = sparkStatus(reachable: false, tps: 15.8, running: 2, lanesTotal: 4, lanesOurs: 2)
            let offline = plotColumn(run(ending, status: lost), age: 16, minutes: 15)
            check(open.isEmpty && !ended.isEmpty && !offline.isEmpty,
                  "A live run does not drop to zero; an ended or offline one does (\(scheme)): "
                  + "\(open.count) \(ended.count) \(offline.count)")


            // Two-hour 2x Retina chart with 80 tok/s readings aged 650, 591, 500, 420s (91s gap):
            // zero green/amber pixels at the gap midpoint AND zero pixels painted below baseline.
            let twoHourBreaks = [
                SparkSample(at: at(-650), value: 80),
                SparkSample(at: at(-591), value: 80),
                SparkSample(at: at(-500), value: 80),
                SparkSample(at: at(-420), value: 80)
            ]
            for threeColumn in [true, false] {
                let thHover = sampleHover(twoHourBreaks, status: now, minutes: 120, threeColumn: threeColumn)
                let thPlot = overviewPlot(thHover)
                let thImg = render(thHover.card, dark: dark, scale: 2)
                let thMidX = thPlot.maxX - thPlot.width * 545.5 / 7200
                let thMid = layerRows(thImg, column: thMidX, in: (thPlot.minY - 2)...(thPlot.maxY + 4))
                let belowBase = stride(from: thPlot.minX, through: thPlot.maxX, by: 0.5).reduce(0) { total, x in
                    let rows = layerRows(thImg, column: x, in: thPlot.maxY...(thPlot.maxY + 4))
                    return total + rows.green.count + rows.amber.count
                }
                check(thMid.green.isEmpty && thMid.amber.isEmpty && belowBase == 0,
                      "2h overview (3col=\(threeColumn)) at 2x keeps 91s gap midpoint empty and nothing below base (\(scheme)): "
                      + "midGreen=\(thMid.green.count) midAmber=\(thMid.amber.count) belowBase=\(belowBase)")
            }
            let thZoomHover = sampleHover(twoHourBreaks, status: now, minutes: 120)
            thZoomHover.card.zoomTo(.spark)
            thZoomHover.card.frame.size = thZoomHover.card.fit(maxWidth: 644)
            let thZoomChart = thZoomHover.card.zoomChart(.spark)
            let thZoomImg = render(thZoomHover.card, dark: dark, scale: 2)
            let thzx0 = thZoomChart.minX + 34, thzx1 = thZoomChart.maxX - 10
            let thzy0 = thZoomChart.minY + 16, thzy1 = thZoomChart.maxY - 20
            let thzMid = layerRows(thZoomImg, column: thzx1 - (thzx1 - thzx0) * 545.5 / 7200, in: (thzy0 - 2)...(thzy1 + 4))
            let thzBelowBase = stride(from: thzx0, through: thzx1, by: 0.5).reduce(0) { total, x in
                let rows = layerRows(thZoomImg, column: x, in: thzy1...(thzy1 + 4))
                return total + rows.green.count + rows.amber.count
            }
            check(thzMid.green.isEmpty && thzMid.amber.isEmpty && thzBelowBase == 0,
                  "2h zoom at 2x keeps 91s gap midpoint empty and nothing below base (\(scheme)): "
                  + "midGreen=\(thzMid.green.count) midAmber=\(thzMid.amber.count) belowBase=\(thzBelowBase)")

            // Explicit idle/nil timestamps 3s away from decode are never crossed by rising or falling ramps.
            let risingExplicit = sampleHover([
                SparkSample(at: at(-890), value: nil),
                SparkSample(at: at(-887), value: 80),
                SparkSample(at: at(-872), value: 80),
                SparkSample(at: at(-700), value: nil)
            ], status: now, minutes: 15)
            let rePlot = overviewPlot(risingExplicit)
            let reImg = render(risingExplicit.card, dark: dark, scale: 2)
            let reAtGap = layerRows(reImg, column: rePlot.maxX - rePlot.width * 890 / 900,
                                    in: (rePlot.minY - 2)...(rePlot.maxY + 2)).green
            let rePastGap = layerRows(reImg, column: rePlot.maxX - rePlot.width * 893 / 900,
                                      in: (rePlot.minY - 2)...(rePlot.maxY + 2)).green
            let reEdge = layerRows(reImg, column: rePlot.minX + 0.75,
                                   in: (rePlot.minY - 2)...(rePlot.maxY + 2)).green
            let reDecode = layerRows(reImg, column: rePlot.maxX - rePlot.width * 887 / 900,
                                     in: (rePlot.minY - 2)...(rePlot.maxY + 2)).green
            check(reAtGap.isEmpty && rePastGap.isEmpty && reEdge.isEmpty && !reDecode.isEmpty,
                  "Rising ramp never crosses explicit nil gap at 890s or holds flat to left edge (\(scheme)): "
                  + "atGap=\(reAtGap.count) pastGap=\(rePastGap.count) edge=\(reEdge.count) decode=\(reDecode.count)")

            let fallingExplicit = sampleHover([
                SparkSample(at: at(-315), value: 80),
                SparkSample(at: at(-300), value: 80),
                SparkSample(at: at(-297), value: nil)
            ], status: now, minutes: 15)
            let fePlot = overviewPlot(fallingExplicit)
            let feImg = render(fallingExplicit.card, dark: dark, scale: 2)
            let feDecode = layerRows(feImg, column: fePlot.maxX - fePlot.width * 300 / 900,
                                     in: (fePlot.minY - 2)...(fePlot.maxY + 2)).green
            let feAtGap = layerRows(feImg, column: fePlot.maxX - fePlot.width * 297 / 900,
                                    in: (fePlot.minY - 2)...(fePlot.maxY + 2)).green
            let fePastGap = layerRows(feImg, column: fePlot.maxX - fePlot.width * 294 / 900,
                                      in: (fePlot.minY - 2)...(fePlot.maxY + 2)).green
            check(!feDecode.isEmpty && feAtGap.isEmpty && fePastGap.isEmpty,
                  "Falling ramp never crosses explicit nil gap at 297s (\(scheme)): "
                  + "decode=\(feDecode.count) atGap=\(feAtGap.count) pastGap=\(fePastGap.count)")

            let edgeHover = run([890, 875, 860, 845], then: [700], status: now)
            let edgePlot = overviewPlot(edgeHover)
            let edge = layerRows(render(edgeHover.card, dark: dark), column: edgePlot.minX + 0.75,
                                 in: (edgePlot.minY - 2)...(edgePlot.maxY + 2)).green
            let plateau = edgePlot.maxY - edgePlot.height * 80 / 92
            check(abs((edge.min() ?? 0) - plateau) < 2,
                  "A run already going at the left edge does not ramp there (\(scheme)): \(edge.min() ?? 0) \(plateau)")

            let breaks = sampleHover([
                SparkSample(at: at(-700), value: 80),
                SparkSample(at: at(-591), value: 80),
                SparkSample(at: at(-650), value: 80)
            ].sorted { $0.at < $1.at } + [
                SparkSample(at: at(-500), value: 80),
                SparkSample(at: at(-420), value: 80)
            ], status: now, minutes: 30)
            let (breakImage, breakChart) = zoom(breaks)
            try write(breakImage, name: "ramps-\(scheme)", to: URL(fileURLWithPath: CommandLine.arguments[1]))
            let bx0 = breakChart.minX + 34, bx1 = breakChart.maxX - 10
            let by0 = breakChart.minY + 16, by1 = breakChart.maxY - 20
            func green(_ age: Double) -> [CGFloat] {
                layerRows(breakImage, column: bx1 - (bx1 - bx0) * age / 1800, in: by0...(by1 + 1)).green
            }
            let flatTop = by1 - (by1 - by0) * 0.8
            let fall = green(582), rise = green(509), middle = green(545.5)
            for (side, rows) in [("falls", fall), ("rises", rise)] {
                check((rows.min() ?? 0) > flatTop + 8 && (rows.max() ?? 0) > by1 - 3,
                      "The line \(side) sharply to zero at a break (\(scheme)): \(rows.min() ?? 0) \(flatTop) \(by1)")
            }
            check(middle.isEmpty, "The ramps leave a clean break at its middle (\(scheme)): \(middle.count)")
            check(breaks.card.sparkFigures(now: at(0))?.low == 80, "Zero ramps never reach the low (\(scheme))")

            let idle = sampleHover([
                SparkSample(at: at(-700), value: 80),
                SparkSample(at: at(-600), value: nil),
                SparkSample(at: at(-500), value: 80)
            ], status: now, minutes: 30)
            let (_, idleChart) = zoom(idle)
            let ix0 = idleChart.minX + 34, ix1 = idleChart.maxX - 10
            let tip = idle.card.sparkScrub(now, figures: idle.card.sparkFigures(now: at(0)), in: idleChart,
                                           at: NSPoint(x: ix1 - (ix1 - ix0) * 600 / 1800, y: idleChart.midY),
                                           now: at(0), palette: palette)
            check(tip?.lines.contains { $0.text == "No speed reading" } == true && tip?.dots.isEmpty == true,
                  "Hovering an idle break reports no speed (\(scheme))")

            // An idle gap on each side of a single reading on the 2-hour overview never erases it.
            let boxed = sampleHover([
                SparkSample(at: at(-615), value: nil),
                SparkSample(at: at(-600), value: 40),
                SparkSample(at: at(-585), value: nil)
            ], status: now, minutes: 120, threeColumn: true)
            let boxPlot = overviewPlot(boxed)
            let boxImg = render(boxed.card, dark: dark, scale: 2)
            let boxX = boxPlot.maxX - boxPlot.width * 600 / 7200
            let boxGreen = stride(from: boxX - 1.5, through: boxX + 1.5, by: 0.5).reduce(0) { total, x in
                total + layerRows(boxImg, column: x, in: (boxPlot.minY - 2)...(boxPlot.maxY + 1)).green.count
            }
            check(boxGreen > 0, "3-col 2h overview at 2x preserves an idle-bracketed reading (\(scheme)): \(boxGreen)")

            // Blocker 1 R6: nearly two hours of continuous decode followed by right-edge alternating idle/decode
            // preserves the full two-hour curve across the plot instead of collapsing it to one column.
            do {
                var longHist: [SparkSample] = []
                var age: Double = 7200
                while age >= 90 {
                    longHist.append(SparkSample(at: at(-age), value: 55))
                    age -= 15
                }
                longHist.append(SparkSample(at: at(-75), value: nil))
                longHist.append(SparkSample(at: at(-60), value: 55))
                longHist.append(SparkSample(at: at(-45), value: nil))
                longHist.append(SparkSample(at: at(-30), value: 55))
                longHist.append(SparkSample(at: at(-15), value: nil))
                longHist.append(SparkSample(at: at(0), value: 55))
                let lhHover = sampleHover(longHist, status: now, minutes: 120, threeColumn: true)
                let lhPlot = overviewPlot(lhHover)
                let lhImg = render(lhHover.card, dark: dark, scale: 2)
                var paintedCols = 0
                for x in stride(from: lhPlot.minX + 1, through: lhPlot.maxX - 4, by: 0.5) {
                    if !layerRows(lhImg, column: x, in: (lhPlot.minY - 2)...(lhPlot.maxY + 1)).green.isEmpty {
                        paintedCols += 1
                    }
                }
                let totalCols = Int((lhPlot.width - 5) * 2)
                check(paintedCols > totalCols * 9 / 10,
                      "2h history + right-edge isolated readings keeps the full 2h curve intact (\(scheme)): "
                      + "painted=\(paintedCols)/\(totalCols)")
            }

            // Blocker 3 R6: 60 alternating isolated readings over 30m never drift into the following idle interval
            // on 1x zoom or 2x overview.
            do {
                var dense: [SparkSample] = []
                for idx in 0..<60 {
                    let age = 3600.0 - Double(idx) * 30.0
                    dense.append(SparkSample(at: at(-age), value: 50))
                    dense.append(SparkSample(at: at(-(age - 15.0)), value: nil))
                }
                dense.append(SparkSample(at: at(0), value: 50))
                let dZoom = sampleHover(dense, status: now, minutes: 120)
                dZoom.card.zoomTo(.spark)
                dZoom.card.frame.size = dZoom.card.fit(maxWidth: 644)
                let dzChart = dZoom.card.zoomChart(.spark)
                let dzPlot = NSRect(x: dzChart.minX + 34, y: dzChart.minY + 16,
                                    width: dzChart.width - 44, height: dzChart.height - 36)
                let dzImg = render(dZoom.card, dark: dark, scale: 1)
                let endRealX = dzPlot.maxX - dzPlot.width * 1830 / 7200
                let nowStartX = dzPlot.maxX - dzPlot.width * 60 / 7200
                let expectedZoomCols = Set((0..<60).map { idx -> CGFloat in
                    let age = 3600.0 - Double(idx) * 30.0
                    return floor(dzPlot.maxX - dzPlot.width * age / 7200)
                })
                let missingZoomCols = expectedZoomCols.filter { x in
                    layerRows(dzImg, column: x, in: (dzPlot.minY - 2)...(dzPlot.maxY + 1)).green.isEmpty
                }
                var idleLeaks = 0
                for x in stride(from: ceil(endRealX) + 2, through: floor(nowStartX) - 2, by: 1) {
                    let cols = layerRows(dzImg, column: x, in: (dzPlot.minY - 2)...(dzPlot.maxY + 1))
                    if !cols.green.isEmpty || !cols.amber.isEmpty { idleLeaks += 1 }
                }
                check(idleLeaks == 0 && missingZoomCols.isEmpty,
                      "60 alternating readings at 1x zoom cover every expected column with zero idle drift (\(scheme)): "
                      + "expected=\(expectedZoomCols.count) missing=\(missingZoomCols.count) leaks=\(idleLeaks)")

                let dOv = sampleHover(dense, status: now, minutes: 120, threeColumn: true)
                let doPlot = overviewPlot(dOv)
                let doImg = render(dOv.card, dark: dark, scale: 2)
                let ovEndX = doPlot.maxX - doPlot.width * 1830 / 7200
                let ovNowX = doPlot.maxX - doPlot.width * 60 / 7200
                let expectedOvCols = Set((0..<60).map { idx -> CGFloat in
                    let age = 3600.0 - Double(idx) * 30.0
                    return floor((doPlot.maxX - doPlot.width * age / 7200) * 2) / 2
                })
                let missingOvCols = expectedOvCols.filter { x in
                    layerRows(doImg, column: x, in: (doPlot.minY - 2)...(doPlot.maxY + 1)).green.isEmpty
                }
                var ovLeaks = 0
                for x in stride(from: ceil(ovEndX * 2) / 2 + 1.0, through: floor(ovNowX * 2) / 2 - 1.0, by: 0.5) {
                    let cols = layerRows(doImg, column: x, in: (doPlot.minY - 2)...(doPlot.maxY + 1))
                    if !cols.green.isEmpty || !cols.amber.isEmpty { ovLeaks += 1 }
                }
                check(ovLeaks == 0 && missingOvCols.isEmpty,
                      "60 alternating readings at 2x overview cover every expected column with zero idle drift (\(scheme)): "
                      + "expected=\(expectedOvCols.count) missing=\(missingOvCols.count) leaks=\(ovLeaks)")
            }

            // Blocker 1 R8: multi-sample explicit idle stretch (660..615s) keeps every explicit idle column empty
            // so the following segment's rising ramp never paints over idle readings.
            do {
                let multiIdle = sampleHover([
                    SparkSample(at: at(-690), value: 80),
                    SparkSample(at: at(-675), value: 80),
                    SparkSample(at: at(-660), value: nil),
                    SparkSample(at: at(-645), value: nil),
                    SparkSample(at: at(-630), value: nil),
                    SparkSample(at: at(-615), value: nil),
                    SparkSample(at: at(-600), value: 80),
                    SparkSample(at: at(-585), value: 80),
                    SparkSample(at: at(-570), value: 80),
                    SparkSample(at: at(-555), value: 80),
                    SparkSample(at: at(-540), value: nil)
                ], status: now, minutes: 120, threeColumn: true)
                let miPlot = overviewPlot(multiIdle)
                let miImg = render(multiIdle.card, dark: dark, scale: 2)
                var idlePaint = 0
                for idleAge in [660.0, 645.0, 630.0, 615.0] {
                    let col = floor((miPlot.maxX - miPlot.width * idleAge / 7200) * 2) / 2
                    let rows = layerRows(miImg, column: col, in: (miPlot.minY - 2)...(miPlot.maxY + 1))
                    idlePaint += rows.green.count + rows.amber.count
                }
                let leftSegCol = floor((miPlot.maxX - miPlot.width * 675 / 7200) * 2) / 2
                let rightSegCol = floor((miPlot.maxX - miPlot.width * 570 / 7200) * 2) / 2
                let leftSegGreen = layerRows(miImg, column: leftSegCol, in: (miPlot.minY - 2)...(miPlot.maxY + 1)).green.count
                let rightSegGreen = layerRows(miImg, column: rightSegCol, in: (miPlot.minY - 2)...(miPlot.maxY + 1)).green.count
                check(idlePaint == 0 && leftSegGreen > 0 && rightSegGreen > 0,
                      "Rising ramp after multi-sample idle stretch leaves all idle columns empty and keeps both segments (\(scheme)): "
                      + "idlePaint=\(idlePaint) leftGreen=\(leftSegGreen) rightGreen=\(rightSegGreen)")
            }

            // Blocker 2 R2: a cached live reading at age 30s stays live through SparkStatus.speedSampleAge (60s)
            // and does not falsely close with a ramp down to zero.
            let fresh30 = reading(-30, decode: 80, prefill: 0, phase: "decoding", split: measured)
            let fresh30Hover = sampleHover([
                SparkSample(at: at(-60), value: 80),
                SparkSample(at: at(-30), value: 80)
            ], status: fresh30, minutes: 15)
            let f30Plot = overviewPlot(fresh30Hover)
            let f30Overview = render(fresh30Hover.card, dark: dark, scale: 2)
            let after30Overview = layerRows(f30Overview, column: f30Plot.maxX - f30Plot.width * 25 / 900,
                                            in: (f30Plot.minY - 1)...(f30Plot.maxY + 1)).green
            check(after30Overview.isEmpty,
                  "Live reading at 30s stays open on overview without a false closing ramp (\(scheme)): after=\(after30Overview.count)")
            let (fresh30Img, fresh30Chart) = zoom(fresh30Hover)
            let fx0 = fresh30Chart.minX + 34, fx1 = fresh30Chart.maxX - 10
            let fy0 = fresh30Chart.minY + 16, fy1 = fresh30Chart.maxY - 20
            let after30Zoom = layerRows(fresh30Img, column: fx1 - (fx1 - fx0) * 25 / 900,
                                        in: (fy0 + (fy1 - fy0) * 0.45)...(fy1 + 1)).green
            check(after30Zoom.isEmpty,
                  "Live reading at 30s stays open on zoom without a false closing ramp (\(scheme)): after=\(after30Zoom.count)")
        }

        // 90-second segment boundary (gapAfter = 90): 90s stays connected, 91s breaks cleanly.
        do {
            let boundary = [
                SparkSample(at: at(-990), value: 80),
                SparkSample(at: at(-900), value: 80),
                SparkSample(at: at(-700), value: nil),
                SparkSample(at: at(-591), value: 80),
                SparkSample(at: at(-500), value: 80)
            ]
            let gapHover = sampleHover(boundary, status: now, minutes: 30)
            let (gapImage, gapChart) = zoom(gapHover)
            let gx0 = gapChart.minX + 34, gx1 = gapChart.maxX - 10
            let gy0 = gapChart.minY + 16, gy1 = gapChart.maxY - 20
            let connectedX = gx1 - (gx1 - gx0) * 945 / 1800
            let brokenX = gx1 - (gx1 - gx0) * 545.5 / 1800
            let connectedCol = layerRows(gapImage, column: connectedX, in: gy0...(gy1 - 1))
            let brokenCol = layerRows(gapImage, column: brokenX, in: gy0...(gy1 - 1))
            check(!connectedCol.green.isEmpty && brokenCol.green.isEmpty,
                  "gapAfter=90 keeps 90s connected and breaks 91s (\(scheme)): "
                  + "90s=\(connectedCol.green.count) 91s=\(brokenCol.green.count)")
        }

        // Scrubbing gives one green dot the tooltip never covers, at ordinary and extreme speeds.
        for (rate, ages, minutes) in [(29.9, [1740.0, 990, 900, 60, 0], 30), (1_000_000.0, [482.0], 15)] {
            let status = reading(0, decode: rate, prefill: rate, phase: "mixed", split: measured)
            let hover = sampleHover(ages.sorted(by: >).map { SparkSample(at: at(-$0), value: rate) }, status: status,
                                    minutes: minutes)
            let (_, chart) = zoom(hover)
            let x0 = chart.minX + 34, x1 = chart.maxX - 10
            for age in ages {
                let point = NSPoint(x: x1 - (x1 - x0) * CGFloat(age / Double(minutes * 60)), y: chart.midY)
                let tip = hover.card.sparkScrub(status, figures: hover.card.sparkFigures(now: at(0)), in: chart,
                                                at: point, now: at(0), palette: palette)
                check(tip?.dots.count == 1
                      && tip?.lines.contains { $0.label.contains("Prefill") || $0.label.contains("Impact") } == false,
                      "Scrub at \(age)s has one decode dot and no prefill row (\(scheme))")
                guard let tip, let dot = tip.dots.first else { continue }
                let frame = chartTooltipFrame(tip.lines, at: tip.x, avoiding: hover.card.scrubAvoidRange(tip),
                                              avoidingY: hover.card.scrubAvoidYRange(tip), in: chart)
                let dotRect = NSRect(x: dot.point.x - 3.5, y: dot.point.y - 3.5, width: 7, height: 7)
                check(!frame.intersects(dotRect), "Tooltip \(frame) clears the scrub dot \(dotRect) (\(scheme))")
                hover.card.scrub = point
                let rendered = render(hover.card, dark: dark)
                check(isGreen(pixel(rendered, dot.point.x, dot.point.y)) && amber(rendered) == 0,
                      "The rendered scrub dot is green with no amber (\(scheme), \(age)s)")
                hover.card.scrub = nil
            }
        }
    }

    // Tooltips: decoding, mixed, busy, a gap, and expired samples outside the visible window.
    let tips = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { tips.stop() }
    let card = tips.checkCard
    for (offset, decode, prefill, phase) in [(-900.0, 108.7, 0.0, "decoding"),
                                             (-600, 29.9, 675.6, "mixed"), (-300, 0, 675.6, "prefilling"),
                                             (-120, 0, 0, "idle"), (0, 100, 0, "decoding")] {
        card.now = at(offset)
        tips.updateSpark(reading(offset, decode: decode, prefill: prefill, phase: phase, split: measured), at: at(offset))
    }
    // Inject an expired sample directly in the card buffer to verify sparkScrub's own visible-window filter.
    card.sparkSamples.insert(SparkSample(at: at(-1810), value: 95), at: 0)
    card.sparkMinutes = 30
    card.zoomTo(.spark)
    card.frame.size = card.fit(maxWidth: 644)
    let chart = card.zoomChart(.spark)
    func hover(_ age: Double) -> [String] {
        card.scrubLines(at: NSPoint(x: chart.maxX - 10 - (chart.width - 44) * age / 1800, y: chart.midY))
    }
    let clean = hover(900), mixed = hover(600), busy = hover(300), gap = hover(120), expired = hover(1800)
    check(clean.contains("Decode 108.7 tok/s") && mixed.contains("Decode 29.9 tok/s"),
          "Decoding and mixed tooltips give the decode speed: \(clean) \(mixed)")
    check(busy.contains("No speed reading") && gap.contains("No speed reading")
          && gap.contains { $0.hasPrefix("Avg decoding") }, "A busy or idle gap has no speed: \(busy) \(gap)")
    check([clean, mixed, busy, gap].joined().allSatisfy { !$0.localizedCaseInsensitiveContains("prefill") },
          "No tooltip mentions prefill")
    check(expired.contains("No speed reading"),
          "An expired sample outside the visible drawing window cannot be scrubbed: \(expired)")
}

/// Lays renders out in one image, so every Spark state can be compared side by side.
@MainActor
private func writeSheet(_ images: [NSBitmapImageRep], columns: Int, name: String, to directory: URL) throws {
    let gap: CGFloat = 8
    let cellWidth = images.map(\.size.width).max()!
    let cellHeight = images.map(\.size.height).max()!
    let rows = (images.count + columns - 1) / columns
    let width = Int(ceil(CGFloat(columns) * (cellWidth + gap) + gap))
    let height = Int(ceil(CGFloat(rows) * (cellHeight + gap) + gap))
    let sheet = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    sheet.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)!
    NSColor.systemGray.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    for (index, image) in images.enumerated() {
        let x = gap + CGFloat(index % columns) * (cellWidth + gap)
        let y = CGFloat(height) - gap - CGFloat(index / columns) * (cellHeight + gap) - image.size.height
        image.draw(in: NSRect(x: x, y: y, width: image.size.width, height: image.size.height))
    }
    NSGraphicsContext.restoreGraphicsState()
    try write(sheet, name: name, to: directory)
}

@MainActor
private func checkActiveDecodeContract(in directory: URL) throws {
    // Whole seconds, so the ISO times in the fixtures round-trip exactly; current, so account readings are live.
    let base = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    func stamp(_ offset: TimeInterval) -> String { UsageDate.format(base.addingTimeInterval(offset)) }
    func decodeJSON(_ object: [String: Any]) -> SparkStatus {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(SparkStatus.self, from: data)
    }
    /// One native Ladder reply taken `offset` seconds after `base`; nil stands for JSON null.
    func native(at offset: TimeInterval, running: Int = 4, waiting: Int = 2, tps: Double? = 66,
                decode: Double?, prefill: Double?, phase: String?, average: Double?,
                last: Double?, lastAt: TimeInterval? = nil, split: [String: Any] = [:]) -> SparkStatus {
        func value(_ number: Double?) -> Any { number as Any? ?? NSNull() }
        let reply: [String: Any] = [
            "reachable": true, "models": [model], "tps": value(tps), "tps_at": stamp(offset),
            "running": running, "waiting": waiting, "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(offset),
            "decode_tps": value(decode), "prefill_tps": value(prefill), "phase": phase as Any? ?? NSNull(),
            "decode_at": stamp(offset), "lane_tps": value(decode.flatMap { $0 > 0 ? $0 / 4 : nil }),
            "active_avg_tps": value(average), "active_avg_lane_tps": value(average.map { $0 / 4 }),
            "active_samples": average == nil ? 0 : 12, "active_window_s": 3600,
            "last_active_avg_tps": value(last), "last_active_avg_lane_tps": value(last.map { $0 / 4 }),
            "last_active_at": last == nil ? NSNull() : stamp(lastAt ?? offset) as Any
        ]
        return decodeJSON(reply.merging(split) { _, new in new })
    }
    /// The Pass 2 fields of a window with `clean` and `mixed` decode samples; nil averages stand for JSON null.
    func split(clean: Double?, mixed: Double?, prefill: Double? = nil, share: Int? = nil, lastClean: Double?,
               lastCleanAt: TimeInterval = 0, tokens: Int? = nil) -> [String: Any] {
        func value(_ number: Double?) -> Any { number as Any? ?? NSNull() }
        return [
            "clean_avg_tps": value(clean), "clean_avg_lane_tps": value(clean.map { $0 / 4 }),
            "clean_samples": clean == nil ? NSNull() : 30 as Any, "mixed_avg_tps": value(mixed),
            "mixed_avg_lane_tps": value(mixed.map { $0 / 4 }), "mixed_samples": mixed == nil ? NSNull() : 12 as Any,
            "mixed_avg_prefill_tps": value(prefill), "prefill_avg_tps": value(prefill.map { $0 - 20 }),
            "prefill_samples": prefill == nil ? NSNull() : 18 as Any, "prefill_share_pct": share as Any? ?? NSNull(),
            "last_clean_avg_tps": value(lastClean),
            "last_clean_at": lastClean == nil ? NSNull() : stamp(lastCleanAt) as Any,
            "waiting_prompt_tokens": tokens as Any? ?? NSNull()
        ]
    }
    func at(_ offset: TimeInterval) -> Date { base.addingTimeInterval(offset) }

    // 1. Every field decodes, and each phase reads as the contract says.
    let decoding = native(at: 0, decode: 66, prefill: 0, phase: "decoding", average: 62.4, last: 62.4)
    check(decoding.hasActiveDecodeFields && decoding.decodeTps == 66 && decoding.prefillTps == 0
          && decoding.phase == .decoding && decoding.laneTps == 16.5 && decoding.activeAvgTps == 62.4
          && decoding.activeAvgLaneTps == 15.6 && decoding.activeSamples == 12 && decoding.activeWindowSeconds == 3600
          && decoding.lastActiveAvgTps == 62.4 && decoding.lastActiveAvgLaneTps == 15.6 && decoding.lastActiveAt == at(0),
          "Active-decode contract decodes every field, including last_active_*")
    check(decoding.isLiveDecoding(at: at(0)) && decoding.headline()?.value == 62.4
          && decoding.headline()?.source == .activeAverage && decoding.bubbleStateText(at: at(0)) == "Decoding"
          && decoding.ageDate(of: decoding.headline()!, at: at(0)) == nil,
          "Decoding shows the active average, undimmed and without an age")
    let mixed = native(at: 15, waiting: 4, decode: 54, prefill: 742.9, phase: "mixed", average: 60, last: 60)
    check(mixed.isLiveDecoding(at: at(15)) && mixed.bubbleStateText(at: at(15)) == "Decoding"
          && mixed.bubbleStateText(at: at(15), short: true) == "Decode" && mixed.effectivePhase(at: at(15))?.label == "Decoding",
          "Mixed reads Decoding everywhere and counts as decoding")
    check(decoding.headline()?.label == "Avg decoding", "The active average is labelled Avg decoding")
    let prefilling = native(at: 30, running: 2, decode: 0, prefill: 742.9, phase: "prefilling", average: 60, last: 60,
                            lastAt: 15)
    check(!prefilling.isLiveDecoding(at: at(30)) && prefilling.bubbleStateText(at: at(30)) == "Busy · 15s"
          && prefilling.headline()?.value == 60 && prefilling.ageDate(of: prefilling.headline()!, at: at(30)) == at(15),
          "Busy before decode is not decoding, and dates the average it keeps: \(prefilling.bubbleStateText(at: at(30)))")
    let idle = native(at: 45, running: 0, waiting: 0, decode: 0, prefill: 0, phase: "idle", average: 60, last: 60,
                      lastAt: 15)
    check(!idle.isLiveDecoding(at: at(45)) && idle.headline()?.value == 60 && idle.bubbleStateText(at: at(45)) == "Idle · 30s",
          "Idle keeps the average with the age of last_active_at, not tps_at: \(idle.bubbleStateText(at: at(45)))")

    // 2. active_avg_tps null shows last_active_avg_tps with the age of last_active_at; a dash only when both are null.
    let carried = native(at: 4000, running: 0, waiting: 0, decode: 0, prefill: 0, phase: "idle", average: nil,
                         last: 60, lastAt: 15)
    check(carried.headline()?.value == 60 && carried.headline()?.source == .lastAverage
          && carried.laneAverage == 15 && carried.bubbleStateText(at: at(4000)) == "Idle · 1h",
          "An emptied window shows the last average dimmed with its age: \(carried.bubbleStateText(at: at(4000)))")
    let carriedPrefill = native(at: 4000, decode: 0, prefill: 300, phase: "prefilling", average: nil, last: 60, lastAt: 15)
    check(carriedPrefill.bubbleStateText(at: at(4000)) == "Busy · 1h"
          && carriedPrefill.bubbleStateText(at: at(4000), short: true) == "Busy · 1h",
          "A carried average keeps its age while busy")
    let carriedAfter = SparkStatus.updated(after: carried, previous: idle, at: at(4000))!
    check(carriedAfter.headline() == carried.headline() && carriedAfter.activeAvgTps == nil,
          "Dockside leaves a reachable native reading as Ladder sent it")
    let never = native(at: 4000, running: 0, waiting: 0, tps: 54, decode: 0, prefill: 0, phase: "idle",
                       average: nil, last: nil)
    let neverAfter = SparkStatus.updated(after: never, previous: idle, at: at(4000))!
    check(never.headline(plottedAverage: 61) == nil && never.speedText == nil && neverAfter.headline() == nil,
          "A dash only when both averages are null: no tps or plotted stand-in, no client carry-over")

    // 3. phase null when prefill is unknown: not "decoding"; running 0 with a decoding phase is decoding.
    let unknown = native(at: 60, decode: 50, prefill: nil, phase: nil, average: 60, last: 60)
    check(!unknown.isLiveDecoding(at: at(60)) && unknown.effectivePhase(at: at(60)) == nil && unknown.decodeTps == 50
          && unknown.bubbleStateText(at: at(60)) == "4 of 4 busy · 0s",
          "A positive decode with no prefill number is not called decoding")
    let noRunning = native(at: 0, running: 0, waiting: 0, decode: 66, prefill: 0, phase: "decoding", average: 66, last: 66)
    let noRunningAfter = SparkStatus.updated(after: noRunning, previous: nil, at: at(0))!
    check(noRunningAfter.isLiveDecoding(at: at(0)) && noRunningAfter.idleSince == nil
          && noRunningAfter.stateText(at: at(0)) == "1 of 4 busy" && SparkLanes(noRunningAfter, setting: 0).lit == 1,
          "Decoding is derived from phase, not the running count: one lane lit, never idle")

    // 4. Offline keeps the last average and its age; a legacy-health Ladder is not mistaken for a native one.
    let lost = SparkStatus.updated(after: nil, previous: idle, at: at(4000))!
    let partial = SparkStatus.updated(after: decodeJSON(["reachable": false, "tps": 9.5]), previous: idle, at: at(4000))!
    for (status, word) in [(lost, "stale"), (partial, "offline")] {
        check(!status.reachable && status.headline()?.value == 60 && status.headline()?.source == .lastAverage
              && status.headline()?.at == at(15) && status.bubbleStateText(at: at(4000)) == "\(word) · 1h",
              "A \(word) Spark keeps the last average and last_active_at")
    }
    let legacyHealth = decodeJSON([
        "reachable": true, "models": [model], "tps": 40.0, "tps_at": stamp(0), "running": 2, "waiting": 0,
        "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(0), "decode_tps": NSNull(), "prefill_tps": NSNull(),
        "phase": NSNull(), "decode_at": NSNull(), "active_avg_tps": NSNull(), "active_samples": 0,
        "active_window_s": 3600, "last_active_avg_tps": NSNull(), "last_active_at": NSNull()
    ])
    check(legacyHealth.hasActiveDecodeFields && legacyHealth.headline(plottedAverage: 30) == nil
          && legacyHealth.speedText == nil,
          "Explicit null contract fields are not an older Ladder: no Dockside average and no cached stand-in")

    // 5. Small speeds and hostile values.
    let tiny = native(at: 0, decode: 0.04, prefill: 0, phase: "decoding", average: 0.04, last: 0.04)
    check(SparkStatus.speedString(0.04) == "<0.1" && SparkStatus.speedString(0.1) == 0.1.formatted(.number.precision(.fractionLength(1)))
          && tiny.speedText == "<0.1", "A speed above 0 and below 0.1 reads <0.1")
    let zeroOnly = decodeJSON([
        "reachable": true, "models": [model], "tps": 0.0, "running": 0, "waiting": 0,
        "lanes_total": 4, "lanes_ours": 0, "checked_at": stamp(0),
        "decode_tps": 0.0, "prefill_tps": 0.0, "phase": "bogus",
        "active_avg_tps": 0.0, "active_avg_lane_tps": 1e20, "active_samples": -5, "last_active_avg_tps": 0.0
    ])
    check(zeroOnly.activeAvgTps == nil && zeroOnly.activeAvgLaneTps == nil && zeroOnly.lastActiveAvgTps == nil
          && zeroOnly.phase == nil && zeroOnly.activeSamples == 0 && zeroOnly.headline() == nil && zeroOnly.speedText == nil,
          "Zero and out-of-range fields are dropped and never display 0")

    // Agent Ladder's split and prefill fields decode cleanly and never change what is shown.
    let throttled = native(at: 15, waiting: 4, decode: 10.4, prefill: 812, phase: "mixed", average: 55, last: 55,
                           split: split(clean: 71, mixed: 10.4, prefill: 640, share: 35, lastClean: 71, tokens: 182_400))
    let cached = try JSONDecoder().decode(SparkStatus.self, from: JSONEncoder().encode(throttled))
    check(cached == throttled, "The wire fields survive the cache round trip")
    check(throttled.headline()?.value == 55 && throttled.headline()?.label == "Avg decoding"
          && throttled.laneAverage == 13.75 && throttled.speedText == SparkStatus.speedString(55),
          "The headline is the decoding average, never the clean split")
    let prefillOnly = native(at: 30, running: 2, decode: 0, prefill: 742.9, phase: "prefilling", average: 55, last: 55,
                             lastAt: 15, split: split(clean: 71, mixed: nil, lastClean: 71))
    check(prefillOnly.headline()?.value == 55 && prefillOnly.chartPoint(at: at(30)) == nil,
          "Busy before decode keeps the decoding average and plots nothing")
    let cleanDecoding = native(at: 0, decode: 72, prefill: 0, phase: "decoding", average: 66, last: 66,
                               split: split(clean: 71, mixed: nil, share: 0, lastClean: 71))
    check(cleanDecoding.headline()?.value == 66 && cleanDecoding.chartPoint(at: at(0)) == 72,
          "Decoding plots the live decode speed")
    let onlyMixed = native(at: 15, decode: 10.4, prefill: 812, phase: "mixed", average: 10.4, last: 10.4,
                           split: split(clean: nil, mixed: 10.4, prefill: 640, share: 100, lastClean: 71))
    check(onlyMixed.headline()?.value == 10.4 && onlyMixed.headline()?.label == "Avg decoding"
          && onlyMixed.laneAverage == 2.6, "An all-mixed window is still Avg decoding")
    let emptied = native(at: 4000, running: 0, waiting: 0, decode: 0, prefill: 0, phase: "idle", average: nil, last: 55,
                         lastAt: 15, split: split(clean: nil, mixed: nil, lastClean: 71, lastCleanAt: 0))
    check(emptied.headline()?.value == 55 && emptied.headline()?.source == .lastAverage
          && emptied.laneAverage == 13.75 && emptied.bubbleStateText(at: at(4000)) == "Idle · 1h",
          "An emptied window shows the last decoding average with its own age")
    let gone = SparkStatus.updated(after: nil, previous: throttled, at: at(4000))!
    check(!gone.reachable && gone.headline()?.value == 55 && gone.headline()?.source == .lastAverage
          && gone.bubbleStateText(at: at(4000)) == "stale · 1h", "Offline keeps the last decoding average")
    let goneSpoken = SparkDrawing.accessibilityText(gone, at: at(4000))
    check(goneSpoken.contains("55.0 tokens per second last, avg decoding")
          && goneSpoken.contains("last average 1 h ago") && !goneSpoken.localizedCaseInsensitiveContains("prefill"),
          "VoiceOver gives the offline bubble's last average: \(goneSpoken)")
    let hostile = native(at: 0, decode: 10, prefill: 5, phase: "mixed", average: nil, last: nil, split: [
        "clean_avg_tps": 0, "mixed_avg_tps": -3, "prefill_share_pct": 140, "last_clean_avg_tps": 0,
        "waiting_prompt_tokens": 1e30, "prefill_avg_tps": 0, "clean_samples": 4
    ])
    check(hostile.headline() == nil && !hostile.hasServerAverage, "Zero and out-of-range split values are dropped")

    // The Dock bubble draws a carried average offline, and a dash only without one.
    func bubble(_ status: SparkStatus, available: CGFloat) -> Data? {
        let dock = DockLocation(frame: NSRect(x: available + 12, y: 4, width: 400, height: 50), orientation: .bottom,
                                screenFrame: NSRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2)
        let reading = UsageReading(label: "Codex", provider: .codex, duration: 7 * 86400, used: 38,
                                   resetsAt: base + 5 * 86400, observedAt: base, stateIsOK: true,
                                   account: "Codex", isWeekly: true)
        let placement = BubblePanel.placement(at: dock, previous: nil, readings: [reading], hasSpark: true)
        let meters = UsageMetersView(frame: NSRect(origin: .zero, size: placement.frame.size))
        meters.stage = placement.stage
        meters.now = at(4000)
        meters.readings = [reading]
        meters.spark = status
        return render(meters, dark: true).tiffRepresentation
    }
    let bare = SparkStatus.updated(after: nil, previous: never, at: at(4000))!
    for (name, available) in [("normal", CGFloat(650)), ("compact", 120)] {
        check(bubble(gone, available: available) != bubble(bare, available: available),
              "Offline \(name) bubble draws the last average where one exists")
    }

    // 6. The chart plots decoding polls, and breaks on busy, idle or unknown phases.
    let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { panel.stop() }
    let card = panel.checkCard
    for (status, offset) in [(decoding, 0.0), (mixed, 15), (mixed, 20), (prefilling, 30), (idle, 45), (unknown, 60)] {
        card.now = at(offset)
        panel.updateSpark(status, at: at(offset))
    }
    let plotted: [Double?] = card.sparkSamples.map { $0.value }
    check(plotted == [66, 54, nil, nil, nil],
          "Decoding polls are plotted; busy, idle and unknown-phase polls mark gaps and repeats add nothing: \(plotted)")
    let figures = card.sparkFigures(now: at(45))
    check(figures?.peak == 66 && figures?.average == 60 && figures?.low == 54,
          "Peak, average and low cover only decoding samples")

    // 7. The zoom tooltip and VoiceOver. The hovered reading is newer than every one before it, so it is plotted.
    let hovered = native(at: 75, waiting: 4, decode: 10.4, prefill: 812, phase: "mixed", average: 55, last: 55,
                         split: split(clean: 71, mixed: 10.4, prefill: 640, share: 35, lastClean: 71, tokens: 182_400))
    card.now = at(75)
    panel.updateSpark(hovered, at: at(75))
    card.zoomTo(.spark)
    card.frame.size = card.fit(maxWidth: 644)
    let chart = card.zoomChart(.spark)
    // The plot ends 10 points inside the chart, at "now", where the mixed sample sits.
    let scrub = card.scrubLines(at: NSPoint(x: chart.maxX - 10, y: chart.midY))
    check(["Decode 10.4 tok/s", "Avg decoding", "Per lane"].allSatisfy { word in scrub.contains { $0.contains(word) } }
          && !scrub.contains { $0.contains("54.0 tok/s") },
          "Spark zoom tooltip reports the hovered decode speed and the average: \(scrub)")
    check(!scrub.contains { $0.contains("30 min avg") || $0.contains("chart avg") },
          "A native Ladder's tooltip carries no second, chart-only average")
    let throttledSpoken = card.accessibilityValue() as? String ?? ""
    check(["Decoding", "10.4 tokens per second live decode",
           "55.0 tokens per second, avg decoding over the last 1 hour", "average \(SparkStatus.speedString(13.75)) per lane",
           "chart of the last 15 minutes"].allSatisfy { throttledSpoken.contains($0) }
          && !throttledSpoken.localizedCaseInsensitiveContains("prefill") && !throttledSpoken.contains("throttled")
          && !throttledSpoken.contains("55.0 tokens per second live"),
          "VoiceOver says the live decode apart from the average, its interval and its lane figure: \(throttledSpoken)")
    card.exitZoom()
    card.now = at(4000)
    panel.updateSpark(carried, at: at(4000))
    let carriedSpoken = card.accessibilityValue() as? String ?? ""
    check(carriedSpoken.contains("60.0 tokens per second last, avg decoding")
          && carriedSpoken.contains("last average 1 h ago"), "VoiceOver gives the carried average and its age: \(carriedSpoken)")

    // 8. Older Ladder fallback averages only Dockside's plotted samples.
    let legacyPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { legacyPanel.stop() }
    func legacy(_ offset: TimeInterval, tps: Double, running: Int, timed: Bool = true) -> SparkStatus {
        var object: [String: Any] = [
            "reachable": true, "models": [model], "tps": tps, "running": running, "waiting": 0,
            "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(offset)
        ]
        if timed { object["tps_at"] = stamp(offset) }
        return decodeJSON(object)
    }
    let legacyIdle = legacy(0, tps: 60, running: 0, timed: false)
    legacyPanel.checkCard.now = at(0)
    legacyPanel.updateSpark(legacy(-30, tps: 40, running: 2), at: at(-30))
    legacyPanel.updateSpark(legacy(-15, tps: 60, running: 2), at: at(-15))
    legacyPanel.updateSpark(legacyIdle, at: at(0))
    let legacyFigures = legacyPanel.checkCard.sparkFigures(now: at(0))
    let legacySpoken = legacyPanel.checkCard.accessibilityValue() as? String ?? ""
    check(!legacyIdle.hasActiveDecodeFields && legacyFigures?.average == 50
          && legacySpoken.contains("50.0 tokens per second last"),
          "Older Ladder without active-decode fields averages only its plotted samples: \(legacySpoken)")

    // 9. Going offline keeps the number on screen.
    let mixedOnly = native(at: 15, decode: 10.4, prefill: 812, phase: "mixed", average: 10.4, last: 10.4,
                           split: split(clean: nil, mixed: 10.4, prefill: 640, share: 100, lastClean: 71))
    let lostMixed = SparkStatus.updated(after: nil, previous: mixedOnly, at: at(20))!
    let lostAgain = SparkStatus.updated(after: decodeJSON(["reachable": false, "tps": 9.5]), previous: lostMixed,
                                        at: at(30))!
    let reloaded = try JSONDecoder().decode(SparkStatus.self, from: JSONEncoder().encode(lostMixed))
    for status in [lostMixed, lostAgain, reloaded, mixedOnly.normalized(at: at(400))] {
        check(status.headline()?.value == 10.4 && status.headline()?.label == "Avg decoding"
              && status.headline()?.at == at(15),
              "Offline keeps the headline that was on screen: \(String(describing: status.headline()))")
    }
    check(SparkStatus.updated(after: nil, previous: emptied, at: at(4000))!.headline()?.value == 55,
          "An already empty window still shows the last decoding average offline")

    // 10. The clean split is never the headline; durations and sample totals are not lane counts.
    for count in [NSNull(), 0 as Any] {
        let unbacked = native(at: 0, decode: 10, prefill: 0, phase: "decoding", average: 40, last: 40,
                              split: ["clean_avg_tps": 71.0, "clean_samples": count])
        check(unbacked.headline()?.value == 40, "A clean average is not the headline")
    }
    let long = native(at: 0, decode: 60, prefill: 0, phase: "decoding", average: 60, last: 60,
                      split: ["active_window_s": 172_800, "active_samples": 1_080_000])
    let fraction = native(at: 0, decode: 60, prefill: 0, phase: "decoding", average: 60, last: 60,
                          split: ["active_window_s": 90.5])
    check(long.activeWindowSeconds == 172_800 && long.activeSamples == 1_080_000 && fraction.activeWindowSeconds == 90.5
          && SparkStatus.windowShort(172_800) == "48 hr" && SparkStatus.windowShort(5400) == "90 min"
          && SparkStatus.windowShort(90.5) == "\(90.5.formatted(.number.precision(.fractionLength(0...1)))) s",
          "A two-day window, a fractional one and a large sample total decode unclamped")

    // 11. A reading more than a minute old claims no phase, rate or inferred lane.
    let oldDecoding = native(at: 0, running: 0, waiting: 0, decode: 66, prefill: 0, phase: "decoding", average: 66,
                             last: 66)
    check(SparkLanes(oldDecoding, setting: 0, at: at(0)).lit == 1 && SparkLanes(oldDecoding, setting: 0, at: at(61)).lit == 0
          && oldDecoding.effectivePhase(at: at(61)) == nil && oldDecoding.liveDecodeSpeed(at: at(61)) == nil,
          "A stale decoding reading with nothing running lights no lane")
    check(prefillOnly.effectivePhase(at: at(91)) == nil && !prefillOnly.bubbleStateText(at: at(91)).contains("Busy")
          && !SparkDrawing.accessibilityText(prefillOnly, at: at(91)).contains("Busy"),
          "A 61-second-old busy reading is not called Busy: \(prefillOnly.bubbleStateText(at: at(91)))")
    check(idle.bubbleStateText(at: at(120)) == "idle · 1m",
          "An old idle reading keeps the average's age: \(idle.bubbleStateText(at: at(120)))")

    // 12. Busy with nothing running is not idle.
    let lonePrefill = native(at: 30, running: 0, waiting: 0, decode: 0, prefill: 743, phase: "prefilling", average: 60,
                             last: 60, lastAt: 15)
    let started = SparkStatus.updated(after: lonePrefill, previous: nil, at: at(30))!
    let lonePrefillSpoken = SparkDrawing.accessibilityText(started, at: at(30))
    check(started.idleSince == nil && started.stateText(at: at(200)) == "0 of 4 busy"
          && lonePrefillSpoken.hasPrefix("Spark 0 of 4 busy, Busy") && !lonePrefillSpoken.contains("idle"),
          "Busy starts no idle clock and is never announced as idle: \(lonePrefillSpoken)")
    let settled = SparkStatus.updated(after: idle, previous: started, at: at(45))!
    check(settled.idleSince == at(45) && settled.stateText(at: at(45)) == "idle",
          "The idle clock starts with the first idle phase")

    // 13. Busy and idle polls break the line, and the tooltip does not reach across gaps.
    let gapPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { gapPanel.stop() }
    let gapCard = gapPanel.checkCard
    for (offset, decode, phase) in [(-30.0, 66.0, "decoding"), (-15, 0, "prefilling"), (-10, 0, "idle"),
                                    (0, 70, "decoding")] {
        gapCard.now = at(offset)
        gapPanel.updateSpark(native(at: offset, decode: decode, prefill: phase == "prefilling" ? 500 : 0, phase: phase,
                                    average: 68, last: 68), at: at(offset))
    }
    let broken: [Double?] = gapCard.sparkSamples.map { $0.value }
    check(broken == [66, nil, nil, 70], "A busy poll and an idle one are gaps: \(broken)")
    gapCard.sparkMinutes = 30
    gapCard.zoomTo(.spark)
    gapCard.frame.size = gapCard.fit(maxWidth: 644)
    let gapChart = gapCard.zoomChart(.spark)
    func hover(age: Double) -> [String] {
        let left = gapChart.minX + 34, right = gapChart.maxX - 10
        return gapCard.scrubLines(at: NSPoint(x: right - (right - left) * age / 1800, y: gapChart.midY))
    }
    check(hover(age: 15).contains("No speed reading") && !hover(age: 15).contains { $0.hasPrefix("Decode") },
          "Hovering a busy moment shows no decode speed: \(hover(age: 15))")
    check(hover(age: 30).contains("Decode 66.0 tok/s") && hover(age: 0).contains("Decode 70.0 tok/s"),
          "Hovering a decoding sample still shows its speed")

    // 14. The decode chart and its tooltip.
    try checkDecodeChart(native: native, split: split, at: at)

    // 16. An older Ladder's speed counts only with a running lane and a time no idle reply has shown.
    let idlePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { idlePanel.stop() }
    var idleValues: [Double] { idlePanel.checkCard.sparkSamples.compactMap { $0.value } }
    var idleStatus: SparkStatus?
    func idlePoll(_ next: SparkStatus, at offset: TimeInterval) {
        idleStatus = SparkStatus.updated(after: next, previous: idleStatus, at: at(offset))
        idlePanel.updateSpark(idleStatus, at: at(offset))
    }
    idlePoll(legacy(0, tps: 40, running: 0), at: 0)
    var cachedBusy: [String: Any] = [
        "reachable": true, "models": [model], "tps": 40.0, "tps_at": stamp(0), "running": 1, "waiting": 0,
        "checked_at": stamp(15)
    ]
    idlePoll(decodeJSON(cachedBusy), at: 15)
    check(idleValues.isEmpty, "A fresh speed with no lane running never enters the average, even once one is: \(idleValues)")
    cachedBusy["tps"] = 44.0
    cachedBusy["tps_at"] = stamp(30)
    cachedBusy["checked_at"] = stamp(30)
    idlePoll(decodeJSON(cachedBusy), at: 30)
    check(idleValues == [44], "A new timestamp with a running lane is averaged: \(idleValues)")

    // 17. Gaps: the first polls count, and the pointer exactly on one finds no speed.
    check(hover(age: 10).contains("No speed reading"), "Hovering exactly on a gap returns no neighbour: \(hover(age: 10))")
    let firstPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { firstPanel.stop() }
    let firstCard = firstPanel.checkCard
    firstCard.now = at(0)
    firstPanel.updateSpark(native(at: -20, decode: 0, prefill: 0, phase: "idle", average: 68, last: 68), at: at(-20))
    firstPanel.updateSpark(native(at: 0, decode: 70, prefill: 0, phase: "decoding", average: 68, last: 68), at: at(0))
    firstCard.sparkMinutes = 30
    firstCard.zoomTo(.spark)
    firstCard.frame.size = firstCard.fit(maxWidth: 644)
    let firstChart = firstCard.zoomChart(.spark)
    let initialGap = firstCard.scrubLines(at: NSPoint(x: firstChart.maxX - 10 - (firstChart.width - 44) * 20 / 1800,
                                                      y: firstChart.midY))
    check(firstCard.sparkSamples.map { $0.value } == [nil, 70] && initialGap.contains("No speed reading"),
          "An idle poll seen before any decoding is a gap too: \(initialGap)")

    // 18. A failed poll's gap does not swallow a reading taken just before it was noticed.
    let gapsPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { gapsPanel.stop() }
    let before = native(at: -30, decode: 66, prefill: 0, phase: "decoding", average: 66, last: 66)
    gapsPanel.updateSpark(before, at: at(-30))
    gapsPanel.updateSpark(SparkStatus.updated(after: nil, previous: before, at: at(0)), at: at(0))
    let recovered = native(at: -5, decode: 70, prefill: 500, phase: "mixed", average: 68, last: 68)
    gapsPanel.updateSpark(recovered, at: at(15))
    gapsPanel.updateSpark(recovered, at: at(16))
    let mended = gapsPanel.checkCard.sparkSamples
    check(mended.map { $0.value } == [66, nil, 70] && mended.last?.at == at(-5) && mended[1].at < at(-5),
          "The recovered reading is plotted after the break, once: \(mended.map(\.value))")
    gapsPanel.updateSpark(SparkStatus.updated(after: nil, previous: recovered, at: at(20)), at: at(20))
    gapsPanel.updateSpark(native(at: -10, decode: 90, prefill: 500, phase: "mixed", average: 68, last: 68), at: at(30))
    check(gapsPanel.checkCard.sparkSamples.map { $0.value } == [66, nil, 70, nil],
          "A reading older than the last sample adds no point")

    // 19. A reading with no time of its own claims nothing instantaneous.
    let undated = decodeJSON(["reachable": true, "models": [model], "running": 0, "decode_tps": 66.0,
                              "prefill_tps": 500.0, "phase": "mixed"])
    let undatedOlder = decodeJSON(["reachable": true, "models": [model], "tps": 40.0, "running": 2])
    let undatedIdle = decodeJSON(["reachable": true, "models": [model], "running": 0])
    check(!undated.isFresh(at: at(0)) && undated.effectivePhase(at: at(0)) == nil && undated.chartPoint(at: at(0)) == nil
          && undated.liveDecodeSpeed(at: at(0)) == nil && SparkLanes(undated, setting: 0, at: at(0)).lit == 0
          && !undatedOlder.isLiveDecoding(at: at(0)) && undatedOlder.effectivePhase(at: at(0)) == nil
          && undatedIdle.effectivePhase(at: at(0)) == nil,
          "Undated readings have no phase, live rate or inferred lane")

    // 20. Idle needs no running lane and either phase idle or, with no phase, no live speed.
    let idleBusy = native(at: 0, running: 1, decode: 0, prefill: 0, phase: "idle", average: 60, last: 60)
    let phaseless = native(at: 0, running: 0, waiting: 0, decode: nil, prefill: 0, phase: nil, average: 60, last: 60)
    check(SparkStatus.updated(after: idleBusy, previous: nil, at: at(0))!.idleSince == nil
          && SparkStatus.updated(after: phaseless, previous: nil, at: at(0))!.idleSince == at(0)
          && SparkStatus.updated(after: phaseless, previous: nil, at: at(0))!.stateText(at: at(0)) == "idle",
          "A running lane holds off the idle clock; no phase and no live speed starts it")

    // 21. An average needs a positive sample count to be shown, kept or restored.
    let zeroClean = native(at: 0, decode: 10, prefill: 0, phase: "decoding", average: nil, last: nil,
                           split: ["clean_avg_tps": 71.0, "clean_samples": 0])
    let zeroCleanGone = SparkStatus.updated(after: nil, previous: zeroClean, at: at(10))!
    check(zeroClean.headline() == nil && zeroCleanGone.headline() == nil && zeroCleanGone.lastCleanAvgTps == nil,
          "A clean average with no samples does not come back after a disconnect")
    for count in [NSNull(), 0 as Any] {
        let unbacked = native(at: 0, decode: 10, prefill: 0, phase: "decoding", average: 40, last: nil,
                              split: ["active_samples": count])
        check(unbacked.headline() == nil && SparkStatus.updated(after: nil, previous: unbacked, at: at(10))!.headline() == nil,
              "An active average without a positive count is neither shown nor retained")
    }

    // 22. A short window keeps its significant digits.
    check(SparkStatus.windowShort(0.04) == "\(0.04.formatted()) s"
          && SparkStatus.windowSpoken(0.04) == "\(0.04.formatted()) seconds",
          "A 0.04 s window does not read 0 s: \(SparkStatus.windowShort(0.04))")

    // 23. A dimmed average shows its age while busy.
    check(prefillOnly.ageDate(of: prefillOnly.headline()!, at: at(30)) == at(15),
          "An average dimmed while busy is dated from its last decoding sample")

    // 25. Mixed traffic puts no amber on the Dock bubble, and the compact cell draws it exactly as it draws decoding.
    for dark in [true, false] {
        let scheme = dark ? "dark" : "light"
        let palette = DocksidePalette(dark: dark)
        func bubble(_ status: SparkStatus, _ stage: DockStage, height: CGFloat, name: String) throws -> NSBitmapImageRep {
            // The normal cell draws nothing when the view is narrower than its layout.
            let width = stage == .normal ? BubblePanel.normalLayout(height: height, count: 1).width : 62
            let meters = UsageMetersView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            meters.stage = stage
            meters.now = at(0)
            meters.readings = []
            meters.spark = status
            let image = render(meters, dark: dark)
            try write(image, name: "\(name)-\(scheme)", to: directory)
            return image
        }
        func amber(_ image: NSBitmapImageRep, height: CGFloat) -> Int {
            let cell = NSRect(x: 0, y: 0, width: image.size.width, height: height)
            return amberCount(image, palette.amber, in: cell) + amberCount(image, palette.legible(palette.amber), in: cell)
        }
        // A four-digit speed still keeps its unit row in the 46-point cell of a tall Dock.
        for speed in [55, 12874.5] {
            let mixed = native(at: 0, decode: 10.4, prefill: 812, phase: "mixed", average: speed, last: speed)
            let decoding = native(at: 0, decode: 10.4, prefill: 0, phase: "decoding", average: speed, last: speed)
            let normal = try bubble(mixed, .normal, height: 50, name: "mixed-normal-\(Int(speed))")
            check(amber(normal, height: 50) == 0, "The normal bubble draws no amber while mixed (\(scheme), \(speed))")
            // The phase word sits left of "tok/s", 36 to 47.5 points below the top of a 50-point cell.
            let layout = BubblePanel.normalLayout(height: 50, count: 1)
            let word = amberCount(normal, palette.secondary,
                                  in: NSRect(x: layout.inset, y: 36, width: layout.columnWidth / 2, height: 11.5))
            check(word > 10, "The normal bubble draws the phase word in secondary gray while mixed (\(scheme), \(speed)): \(word) pixels")
            let compact = try bubble(mixed, .compact, height: 100, name: "mixed-compact-\(Int(speed))")
            let plain = try bubble(decoding, .compact, height: 100, name: "decoding-compact-\(Int(speed))")
            check(amber(compact, height: 100) == 0
                  && compact.representation(using: .png, properties: [:]) == plain.representation(using: .png, properties: [:]),
                  "The compact bubble draws mixed as decoding, digits over units, with no amber (\(scheme), \(speed))")
            // The unit row sits 9.5 to 19.5 points above the bottom at the largest compact scale, 1.25.
            let unit = amberCount(compact, palette.resetText, in: NSRect(x: 0, y: 100 - 19.5 * 1.25, width: 62, height: 10 * 1.25))
            check(unit > 10, "The unit row is drawn under the number while mixed (\(scheme), \(speed)): \(unit) pixels")
        }
    }

    let oldLadder = native(at: 0, decode: 66, prefill: 0, phase: "decoding", average: 62.4, last: 62.4)
    let preContract = legacy(0, tps: 41.8, running: 2)
    try renderStates([
        ("clean", cleanDecoding, at(0)), ("throttled", throttled, at(15)), ("busy", prefillOnly, at(30)),
        ("idle", native(at: 45, running: 0, waiting: 0, decode: 0, prefill: 0, phase: "idle", average: 55, last: 55,
                        lastAt: 15, split: split(clean: 71, mixed: 10.4, prefill: 640, share: 35, lastClean: 71)),
         at(345)),
        ("emptied", emptied, at(4000)), ("only-mixed", onlyMixed, at(15)), ("never", never, at(4000)),
        ("offline", gone, at(4000)), ("old-ladder", oldLadder, at(0)), ("pre-contract", preContract, at(0)),
        ("tiny", tiny, at(0)),
        ("long-model", native(at: 15, waiting: 14, decode: 10.4, prefill: 1287, phase: "mixed", average: 55, last: 55,
                              split: split(clean: 71, mixed: 10.4, prefill: 640, share: 35, lastClean: 71)
                                  .merging(["models": [String(repeating: "extremelylongmodelname", count: 5)],
                                            "active_window_s": 5400]) { _, new in new }), at(15)),
        ("throttled-now", throttled, at(15)), ("lone-busy", started, at(30)), ("stale", prefillOnly, at(120)),
        ("offline-mixed", lostMixed, at(4000)), ("offline-15m", gone, at(900)),
        ("old-offline", SparkStatus.updated(after: nil, previous: preContract, at: at(900))!, at(900)),
        ("unreachable", SparkStatus.updated(after: decodeJSON(["reachable": false, "tps": 9.5]), previous: throttled,
                                            at: at(900))!, at(900))
    ], in: directory)
}

/// Draws each state as the Dock bubble (normal and compact), the overlay tile (two and three columns) and the zoomed
/// card, dark and light.
@MainActor
private func checkAdaptiveSpark(in directory: URL) throws {
    let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970).rounded(.down))
    func at(_ offset: TimeInterval) -> Date { base.addingTimeInterval(offset) }
    func stamp(_ offset: TimeInterval) -> String { UsageDate.format(at(offset)) }
    /// An idle current-Ladder reply with every average an explicit null.
    func idle(_ offset: TimeInterval, _ extra: [String: Any] = [:]) -> SparkStatus {
        var object: [String: Any] = [
            "reachable": true, "models": [model], "tps": NSNull(), "running": 0, "waiting": 0, "lanes_total": 16,
            "checked_at": stamp(offset), "decode_tps": NSNull(), "prefill_tps": NSNull(), "phase": "idle",
            "decode_at": stamp(offset), "active_avg_tps": NSNull(), "active_samples": 0,
            "last_active_avg_tps": NSNull(), "clean_avg_tps": NSNull(), "last_clean_avg_tps": NSNull()
        ]
        object.merge(extra) { _, new in new }
        return try! JSONDecoder().decode(SparkStatus.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func cached(_ status: SparkStatus) throws -> SparkStatus {
        try JSONDecoder().decode(SparkStatus.self, from: JSONEncoder().encode(status))
    }

    // Cold start: only a Ladder that says its speed is counter-backed or legacy may stand a reading in.
    let reading: [String: Any] = ["tps": 42.0, "tps_at": stamp(0)]
    for source in ["counter", "legacy"] {
        let cold = idle(0, reading.merging(["speed_source": source]) { _, new in new })
        check(cold.headline()?.value == 42 && cold.headline()?.source == .lastReading
              && cold.headline(plottedAverage: 30)?.source == .plottedAverage
              && cold.headline(plottedAverage: 30)?.value == 30,
              "A \(source) speed source with no average yet shows its reading")
        let started = SparkStatus.updated(after: cold, previous: nil, at: at(0))!
        let lost = SparkStatus.updated(after: nil, previous: started, at: at(15))!
        let bare = try JSONDecoder().decode(SparkStatus.self, from: Data(#"{"reachable":false}"#.utf8))
        let down = SparkStatus.updated(after: bare, previous: started, at: at(15))!
        let restored = try cached(lost)
        for status in [started, lost, down, restored, started.normalized(at: at(400))] {
            check(status.tps == 42 && status.tpsAt == at(0) && status.headline()?.value == 42
                  && status.speedSource?.rawValue == source,
                  "A \(source) reading keeps its speed, time and source offline and cached: \(String(describing: status.headline()))")
        }
    }
    for extra in [["speed_source": "native"], [:]] as [[String: Any]] {
        let native = idle(0, reading.merging(extra) { _, new in new })
        check(native.headline(plottedAverage: 30) == nil && native.headline() == nil,
              "A native Ladder's explicit nulls still show no speed: \(extra)")
    }

    // A completed burst is plotted once, lights no lane and is followed by the idle break.
    let burst: [String: Any] = ["speed_source": "counter", "recent_decode_tps": 55.0, "recent_prefill_tps": 400.0,
                                "recent_at": stamp(7)]
    let finished = idle(15, burst)
    let recached = try cached(finished)
    check(recached == finished && finished.recentChartPoint(at: at(15))?.speed == 55
          && finished.recentChartPoint(at: at(15))?.at == at(7), "The burst fields decode and survive the cache")
    check(idle(15, ["speed_source": "counter", "recent_prefill_tps": 400.0, "recent_at": stamp(7)])
        .recentChartPoint(at: at(15)) == nil, "A prefill-only burst is never plotted")
    check(finished.recentChartPoint(at: at(68)) == nil && finished.recentChartPoint(at: at(400)) == nil,
          "An old burst is not plotted")
    let gone = SparkStatus.updated(after: nil, previous: finished, at: at(20))!
    let regone = try cached(gone)
    check(gone.recentChartPoint(at: at(20)) == nil && regone.recentChartPoint(at: at(20)) == nil,
          "A burst is never carried into an offline status")
    check(finished.busyLanes(at: at(15)) == 0 && SparkLanes(finished, setting: 0, at: at(15)).lit == 0
          && finished.chartPoint(at: at(15)) == nil, "A completed burst lights no lane")
    let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { panel.stop() }
    let card = panel.checkCard
    var plotted: [Double?] { card.sparkSamples.map { $0.value } }
    func poll(_ status: SparkStatus, at offset: TimeInterval) {
        card.now = at(offset)
        panel.updateSpark(status, at: at(offset))
    }
    poll(idle(0), at: 0)
    poll(finished, at: 15)
    check(plotted == [nil, 55, nil], "A burst between polls is a point followed by a break: \(plotted)")
    poll(idle(30, burst), at: 30)
    check(plotted.compactMap { $0 } == [55] && plotted.last == .some(nil), "A repeated burst plots once: \(plotted)")
    // A reading timed no later than its burst, and a burst stamped ahead of this Mac's clock.
    poll(idle(45, ["decode_at": stamp(40), "recent_decode_tps": 60.0, "recent_at": stamp(40)]), at: 45)
    poll(idle(60, ["recent_decode_tps": 65.0, "recent_at": stamp(70)]), at: 60)
    check(plotted == [nil, 55, nil, nil, 60, nil, 65, nil], "Every burst is followed by its own break: \(plotted)")

    // A different model set starts the chart over; the same set in another order does not.
    let pair = [model, secondModel]
    poll(idle(75, ["models": pair, "recent_decode_tps": 70.0, "recent_at": stamp(72)]), at: 75)
    check(plotted == [70, nil], "A model switch drops the old model's points: \(plotted)")
    poll(idle(90, ["models": [" \(secondModel) ", model]]), at: 90)
    poll(idle(105, ["models": [String]()]), at: 105)
    check(plotted.compactMap { $0 } == [70], "The same models, or none named, keep the chart: \(plotted)")
    poll(idle(120, ["models": [secondModel]]), at: 120)
    check(plotted.compactMap { $0 }.isEmpty, "Dropping a model starts over: \(plotted)")

    for (name, short) in [("DeepSeek-V4.1-Flash-1214-DERISKED-FP8", "DeepSeek V4.1 Flash"),
                          ("NemoChonk-Flash-422B-Derisked", "NemoChonk Flash 422B"),
                          ("Qwen/Qwen3-Coder-Next-FP8", "Qwen3 Coder Next"),
                          ("Llama-3.3-70B-Instruct-AWQ", "Llama 3.3 70B"), ("glm-4.7-flash", "glm 4.7 flash"),
                          ("Model_Big-4.5bpw-exl3", "Model Big"), ("Qwen3-Next-80B-A3B", "Qwen3 Next 80B"),
                          ("mistral", "mistral"), ("org/chat", "chat")] {
        let shown = idle(0, ["models": [name]]).shortModel
        check(shown == short, "\(name) reads \(short): \(shown ?? "-")")
    }

    // Sixteen lanes on the bubble, the overview tile and the zoomed card, and +N past them.
    let sixteen = idle(0, ["running": 16, "phase": "decoding", "decode_tps": 80.0, "speed_source": "counter",
                           "models": ["DeepSeek-V4.1-Flash-1214-DERISKED-FP8"]])
    let over = idle(0, ["running": 19, "lanes_total": 19])
    check(SparkLanes(sixteen, setting: 0, at: at(0)).lit == 16 && SparkLanes(over, setting: 0, at: at(0)).shown == 16
          && SparkLanes(over, setting: 0, at: at(0)).extraWaiting == 3, "Sixteen lanes draw, the rest wait as +N")
    let hover = HoverCardPanel()
    hover.card.now = at(0)
    hover.update([], spark: sixteen, sparkSamples: [])
    _ = hover.size(maxWidth: 800, maxHeight: 700)
    hover.card.frame.size = hover.card.fit(maxWidth: 644)
    try write(render(hover.card, dark: true), name: "lanes-16-overview", to: directory)
    hover.card.zoomTo(.spark)
    hover.card.frame.size = hover.card.fit(maxWidth: 644)
    try write(render(hover.card, dark: true), name: "lanes-16-zoom", to: directory)

    // Regression 1: Model swaps never retain old speeds, averages, speed_source, speedTimes, or idle state.
    func raw(_ object: [String: Any]) -> SparkStatus {
        try! JSONDecoder().decode(SparkStatus.self, from: JSONSerialization.data(withJSONObject: object))
    }
    let modelACounter = SparkStatus.updated(
        after: idle(0, ["models": [model], "speed_source": "counter", "tps": 42.0, "tps_at": stamp(0),
                        "recent_decode_tps": 55.0, "recent_at": stamp(0)]),
        previous: nil, at: at(0)
    )!
    let modelBIdle = raw(["reachable": true, "models": [secondModel], "running": 0, "waiting": 0,
                          "lanes_total": 8, "checked_at": stamp(15)])
    let swappedIdle = SparkStatus.updated(after: modelBIdle, previous: modelACounter, at: at(15))!
    check(swappedIdle.tps == nil && swappedIdle.tpsAt == nil && swappedIdle.headline() == nil
          && swappedIdle.speedSource == nil && swappedIdle.speedTimes == SparkStatus.SpeedTimes()
          && swappedIdle.idleSince == at(15),
          "Model swap to idle reply with omitted tps does not inherit old counter speed or idle clock")

    let modelANative = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "tps": 71.0, "tps_at": stamp(0), "running": 2,
                    "waiting": 0, "lanes_total": 4, "checked_at": stamp(0), "decode_tps": 71.0,
                    "prefill_tps": 0, "phase": "decoding", "decode_at": stamp(0), "clean_avg_tps": 71.0,
                    "clean_samples": 4, "last_clean_avg_tps": 71.0, "last_clean_at": stamp(0),
                    "active_avg_tps": 64.0, "active_samples": 5, "last_active_avg_tps": 64.0,
                    "last_active_at": stamp(0)]),
        previous: nil, at: at(0)
    )!
    let modelBOffline = raw(["reachable": false, "models": [secondModel], "checked_at": stamp(15)])
    let swappedOffline = SparkStatus.updated(after: modelBOffline, previous: modelANative, at: at(15))!
    check(swappedOffline.tps == nil && swappedOffline.lastCleanAvgTps == nil
          && swappedOffline.lastActiveAvgTps == nil && swappedOffline.headline() == nil
          && swappedOffline.speedSource == nil && swappedOffline.models == [secondModel],
          "Partial offline model swap does not inherit previous model's clean or active averages")
    let modelACached = try cached(modelANative)
    let swappedFromCache = SparkStatus.updated(after: modelBOffline, previous: modelACached, at: at(15))!
    check(swappedFromCache.lastCleanAvgTps == nil && swappedFromCache.lastActiveAvgTps == nil
          && swappedFromCache.headline() == nil,
          "Cached model A averages do not bleed onto a partial offline model B reply")
    let partialNoModels = SparkStatus.updated(after: raw(["reachable": false, "checked_at": stamp(15)]),
                                              previous: modelANative, at: at(15))!
    check(partialNoModels.models == [model] && partialNoModels.lastCleanAvgTps == 71,
          "Partial offline reply that omits models still carries the previous model's averages")

    // Regression 2: Late burst inserts chronologically before a real idle gap, renders, preserves the gap,
    // deduplicates repeats, keeps near-exact timestamp when recent_at == now, and colliding burst timestamps do not
    // block earlier distinct bursts.
    let latePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { latePanel.stop() }
    let lateCard = latePanel.checkCard
    func latePoll(_ status: SparkStatus, at offset: TimeInterval) {
        lateCard.now = at(offset)
        latePanel.updateSpark(status, at: at(offset))
    }
    latePoll(idle(0), at: 0)
    // Real idle gap at 14.5 (with own timestamp at 14.5 so it is not synthetic).
    latePoll(idle(14.5, ["decode_at": stamp(14.5)]), at: 14.5)
    // Late burst stamped 14 arrives at 15.
    let lateBurst = idle(15, ["speed_source": "counter", "recent_decode_tps": 55.0, "recent_at": stamp(14)])
    latePoll(lateBurst, at: 15)
    let lateSamples = lateCard.sparkSamples
    check(lateSamples.map { $0.value } == [nil, 55, nil, nil]
          && lateSamples.map(\.at) == [at(0), at(14), at(14.5), at(15)],
          "Late burst at 14 inserts chronologically before real idle gap at 14.5: \(lateSamples.map { ($0.at.timeIntervalSince(base), $0.value) })")
    // Verify the late burst renders on the chart.
    lateCard.frame.size = lateCard.fit(maxWidth: 644)
    _ = render(lateCard, dark: true)
    // Duplicate poll with the same recent_at does not double-plot.
    latePoll(idle(30, ["speed_source": "counter", "recent_decode_tps": 55.0, "recent_at": stamp(14)]), at: 30)
    check(lateCard.sparkSamples.compactMap { $0.value } == [55],
          "Duplicate poll with the same recent_at does not double-plot: \(lateCard.sparkSamples.compactMap { $0.value })")
    // Burst stamped at recent_at == now is not shifted back by a full second and still has a trailing break.
    latePoll(idle(45, ["speed_source": "counter", "recent_decode_tps": 61.0, "recent_at": stamp(45)]), at: 45)
    let nowBurstSample = lateCard.sparkSamples.last { $0.value != nil }
    check(nowBurstSample != nil && abs(nowBurstSample!.at.timeIntervalSince(at(45))) < 0.05
          && lateCard.sparkSamples.last?.value == nil,
          "A burst with recent_at == now stays within 50ms of now and is followed by an idle break")
    // Colliding burst at 60 is skipped by timestamp deduplication without blocking an earlier distinct burst at 55.
    let liveAt60 = idle(60, ["running": 1, "phase": "decoding", "decode_tps": 80.0, "decode_at": stamp(60),
                             "speed_source": "counter"])
    latePoll(liveAt60, at: 60)
    // Duplicate burst at 60 is rejected by timestamp deduplication without blocking an earlier distinct burst at 55.
    latePoll(idle(65, ["speed_source": "counter", "recent_decode_tps": 72.0, "recent_at": stamp(60)]), at: 65)
    latePoll(idle(70, ["speed_source": "counter", "recent_decode_tps": 68.0, "recent_at": stamp(55)]), at: 70)
    check(lateCard.sparkSamples.compactMap { $0.value } == [55, 61, 68, 80],
          "Timestamp deduplication skips colliding burst at 60 without blocking distinct burst at 55: \(lateCard.sparkSamples.compactMap { $0.value })")

    // Regression 3: Offline reply after a counter reading with omitted speed_source and explicit null averages
    // does not inherit .counter and returns headline(plottedAverage: 40) == nil.
    let offlineNativeNullsTpsNull = raw([
        "reachable": false, "models": [model], "tps": NSNull(), "checked_at": stamp(15),
        "decode_tps": NSNull(), "prefill_tps": NSNull(), "phase": NSNull(), "decode_at": NSNull(),
        "active_avg_tps": NSNull(), "active_samples": 0, "last_active_avg_tps": NSNull(),
        "clean_avg_tps": NSNull(), "last_clean_avg_tps": NSNull()
    ])
    let offlineNativeNullsTpsOmitted = raw([
        "reachable": false, "models": [model], "checked_at": stamp(15),
        "decode_tps": NSNull(), "active_avg_tps": NSNull(), "active_samples": 0,
        "last_active_avg_tps": NSNull(), "clean_avg_tps": NSNull(), "last_clean_avg_tps": NSNull()
    ])
    for (label, reply) in [("tps null", offlineNativeNullsTpsNull), ("tps omitted", offlineNativeNullsTpsOmitted)] {
        let merged = SparkStatus.updated(after: reply, previous: modelACounter, at: at(15))!
        let recachedNulls = try cached(merged)
        check(merged.speedSource == nil && merged.headline(plottedAverage: 40) == nil && merged.headline() == nil
              && recachedNulls.speedSource == nil && recachedNulls.headline(plottedAverage: 40) == nil,
              "Offline explicit native nulls (\(label)) after counter reading do not inherit .counter or show plotted average")
    }

    // Regression 4: Active decoding reading with missing instantaneous speed and recent_decode_tps does not plot burst.
    let activeMissingSpeed = idle(15, ["running": 1, "phase": "decoding", "decode_tps": NSNull(),
                                       "recent_decode_tps": 55.0, "recent_at": stamp(12)])
    check(activeMissingSpeed.recentChartPoint(at: at(15)) == nil,
          "Active decoding reading with missing decode_tps rejects recent_decode_tps burst")
    let activePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { activePanel.stop() }
    activePanel.updateSpark(activeMissingSpeed, at: at(15))
    check(activePanel.checkCard.sparkSamples.compactMap { $0.value }.isEmpty,
          "Active decoding reading with missing decode_tps plots no burst")

    // Regression 5: Full 2-hour window of burst + idle gap every 15s (480 bursts + 480 gaps = 960 entries)
    // retains the entire 2-hour span without evicting the first 45 minutes.
    let twoHourPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { twoHourPanel.stop() }
    twoHourPanel.setSparkDisplay(lanes: 0, historyMinutes: 120)
    let endOffset: TimeInterval = 7200
    for step in 0..<480 {
        let pollOffset = Double(step) * 15 + 15
        let burstOffset = pollOffset - 5
        let burstReply = idle(pollOffset, ["speed_source": "counter", "recent_decode_tps": 50.0 + Double(step % 10),
                                           "recent_at": stamp(burstOffset)])
        twoHourPanel.updateSpark(burstReply, at: at(pollOffset))
    }
    twoHourPanel.checkCard.now = at(endOffset)
    let twoHourSamples = twoHourPanel.checkCard.sparkSamples
    let twoHourBursts = twoHourSamples.filter { $0.value != nil }
    let twoHourSpan = (twoHourBursts.last?.at.timeIntervalSince(twoHourBursts.first?.at ?? at(endOffset))) ?? 0
    check(twoHourBursts.count == 480 && twoHourSpan >= 7180,
          "2-hour buffer retains all 480 bursts and gaps across full 2-hour span (got \(twoHourBursts.count) bursts, span \(Int(twoHourSpan))s)")

    // Regression 6 (P3 #2): Counter-mode headline(.plottedAverage) dates from the newest accepted plotted decode time
    // (including a fresh burst), not an older tpsAt.
    let counterCold = SparkStatus.updated(
        after: idle(0, ["speed_source": "counter", "tps": 42.0, "tps_at": stamp(0)]),
        previous: nil, at: at(0)
    )!
    let counterAfterBurst = SparkStatus.updated(
        after: idle(120, ["speed_source": "counter", "tps": 42.0, "tps_at": stamp(0),
                          "recent_decode_tps": 58.0, "recent_at": stamp(115)]),
        previous: counterCold, at: at(120)
    )!
    let burstHeadline = counterAfterBurst.headline(plottedAverage: 58.0, plottedAt: at(115))
    check(burstHeadline?.source == .plottedAverage && burstHeadline?.at == at(115),
          "Counter-mode plottedAverage headline uses the fresh burst timestamp (115s), not older tpsAt (0s): \(String(describing: burstHeadline?.at))")
    check(counterAfterBurst.bubbleStateText(at: at(120), headline: burstHeadline) == "Idle · 5s",
          "Normal bubble state text uses the plotted burst headline age (5s), not tps_at (2m): \(counterAfterBurst.bubbleStateText(at: at(120), headline: burstHeadline))")
    let preferPlotted = counterAfterBurst.headline(plottedAverage: 58.0, plottedAt: at(90))
    check(preferPlotted?.at == at(90),
          "Explicit plottedAt takes precedence over speedTimes.decoded (90s vs 115s): \(String(describing: preferPlotted?.at))")

    // Regression 7 (Round 2 P1 #1): Model change across an unnamed intermediate reply (and through cache) drops old speeds.
    let unnamedMiddle = SparkStatus.updated(
        after: raw(["reachable": true, "running": 0, "waiting": 0, "lanes_total": 8, "checked_at": stamp(15),
                    "speed_source": "counter"]),
        previous: modelACounter, at: at(15)
    )!
    check(unnamedMiddle.models.isEmpty && unnamedMiddle.tps == 42 && unnamedMiddle.modelIdentity == [model],
          "Unnamed intermediate reply keeps public models empty while preserving carried model identity")
    let modelBAfterUnnamed = SparkStatus.updated(
        after: raw(["reachable": true, "models": [secondModel], "running": 0, "waiting": 0,
                    "lanes_total": 8, "checked_at": stamp(30), "speed_source": "counter"]),
        previous: unnamedMiddle, at: at(30)
    )!
    check(modelBAfterUnnamed.tps == nil && modelBAfterUnnamed.tpsAt == nil && modelBAfterUnnamed.idleSince == at(30),
          "Model B after unnamed intermediate reply does not inherit Model A speed or idle clock")
    let cachedUnnamed = try cached(unnamedMiddle)
    let modelBAfterCachedUnnamed = SparkStatus.updated(
        after: raw(["reachable": true, "models": [secondModel], "running": 0, "waiting": 0,
                    "lanes_total": 8, "checked_at": stamp(30), "speed_source": "counter"]),
        previous: cachedUnnamed, at: at(30)
    )!
    check(modelBAfterCachedUnnamed.tps == nil && modelBAfterCachedUnnamed.headline() == nil,
          "Cached unnamed intermediate reply still prevents Model A speed bleeding into Model B")

    // Regression 8 (Round 2 P1 #2 & P2 #3): Burst colliding with an idle gap at exact timestamp 15 still plots
    // and preserves a break; out-of-order burst at 20 after burst at 25 still plots; delayed idle gap at 20 after
    // live decoding at 30 inserts chronologically and separates burst at 15 from live decoding at 30.
    let gapPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { gapPanel.stop() }
    gapPanel.updateSpark(idle(15, ["decode_at": stamp(15)]), at: at(15))
    gapPanel.updateSpark(idle(22, ["running": 1, "phase": "decoding", "decode_tps": 77.0, "decode_at": stamp(22),
                                   "speed_source": "counter"]), at: at(22))
    gapPanel.updateSpark(idle(30, ["speed_source": "counter", "recent_decode_tps": 52.0, "recent_at": stamp(15)]),
                         at: at(30))
    gapPanel.checkCard.now = at(30)
    let afterGapCollide = gapPanel.checkCard.sparkSamples
    check(afterGapCollide.contains(where: { $0.at == at(15) && $0.value == 52 })
          && afterGapCollide.contains(where: { $0.at > at(15) && $0.at < at(22) && $0.value == nil }),
          "Burst at exact idle-gap timestamp 15 replaces gap and re-inserts break before live decode at 22: \(afterGapCollide.map { ($0.at.timeIntervalSince(base), $0.value) })")
    gapPanel.updateSpark(idle(35, ["speed_source": "counter", "recent_decode_tps": 64.0, "recent_at": stamp(25)]),
                         at: at(35))
    gapPanel.updateSpark(idle(40, ["speed_source": "counter", "recent_decode_tps": 59.0, "recent_at": stamp(20)]),
                         at: at(40))
    gapPanel.checkCard.now = at(40)
    check(gapPanel.checkCard.sparkSamples.compactMap { $0.value } == [52, 59, 77, 64],
          "Out-of-order burst at 20 after burst at 25 still plots chronologically: \(gapPanel.checkCard.sparkSamples.compactMap { $0.value })")

    // Regression 10 (Round 3 P1 & P2s):
    // 1) recall restores model identity across unnamed counter reply after poller restart.
    var restartedUnnamed = raw(["reachable": true, "running": 0, "waiting": 0, "lanes_total": 8,
                                "checked_at": stamp(15), "speed_source": "counter", "tps": 42.0, "tps_at": stamp(15)])
    restartedUnnamed.recall(modelACounter.speedTimes, models: modelACounter.identityModels)
    let restartedUnnamedMerged = SparkStatus.updated(after: restartedUnnamed, previous: nil, at: at(15))!
    let modelBAfterRestart = SparkStatus.updated(
        after: raw(["reachable": true, "models": [secondModel], "running": 0, "waiting": 0,
                    "lanes_total": 8, "checked_at": stamp(30), "speed_source": "counter"]),
        previous: restartedUnnamedMerged, at: at(30)
    )!
    check(restartedUnnamedMerged.models.isEmpty && restartedUnnamedMerged.modelIdentity == [model]
          && modelBAfterRestart.tps == nil && modelBAfterRestart.headline() == nil,
          "Recall restores model identity onto unnamed reply so subsequent Model B drops old speed")

    // 2) Offline explicit speed_source=legacy clears native chart speeds.
    let offlineLegacyPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { offlineLegacyPanel.stop() }
    offlineLegacyPanel.updateSpark(idle(0, ["running": 1, "phase": "decoding", "decode_tps": 71.0, "decode_at": stamp(0),
                                            "speed_source": "native"]), at: at(0))
    let offlineLegacyReply = raw(["reachable": false, "models": [model], "speed_source": "legacy",
                                  "tps": 21.0, "tps_at": stamp(15), "checked_at": stamp(15)])
    offlineLegacyPanel.updateSpark(offlineLegacyReply, at: at(15))
    offlineLegacyPanel.checkCard.now = at(15)
    check(offlineLegacyReply.measurement(at: at(15)) == .legacy
          && offlineLegacyPanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty
          && offlineLegacyReply.headline()?.value == 21,
          "Offline explicit speed_source=legacy clears native chart and shows 21")

    // 3) Live-sample collision at exact timestamp 15 preserves live sample and inserts idle break immediately after.
    let liveCollidePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { liveCollidePanel.stop() }
    liveCollidePanel.updateSpark(idle(15, ["running": 1, "phase": "decoding", "decode_tps": 70.0, "decode_at": stamp(15),
                                           "speed_source": "counter"]), at: at(15))
    liveCollidePanel.updateSpark(idle(15, ["decode_at": stamp(15), "speed_source": "counter",
                                           "recent_decode_tps": 55.0, "recent_at": stamp(15)]), at: at(30))
    liveCollidePanel.updateSpark(idle(45, ["running": 1, "phase": "decoding", "decode_tps": 75.0, "decode_at": stamp(45),
                                           "speed_source": "counter"]), at: at(45))
    liveCollidePanel.checkCard.now = at(45)
    let collidedSamples = liveCollidePanel.checkCard.sparkSamples
    check(collidedSamples.contains(where: { $0.at == at(15) && $0.value == 70 })
          && collidedSamples.contains(where: { $0.at > at(15) && $0.at < at(45) && $0.value == nil })
          && collidedSamples.contains(where: { $0.at == at(45) && $0.value == 75 }),
          "Live-sample collision at 15 preserves live sample and inserts idle break before 45: \(collidedSamples.map { ($0.at.timeIntervalSince(base), $0.value) })")

    // 4) Partial offline reply omitting measurement fields preserves burst-only counter headline.
    let burstOnlyCounter = SparkStatus.updated(
        after: idle(0, ["models": [model], "speed_source": "counter", "tps": NSNull(),
                        "recent_decode_tps": 55.0, "recent_at": stamp(0)]),
        previous: nil, at: at(0)
    )!
    let partialOfflineSameModel = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "checked_at": stamp(15)]),
        previous: burstOnlyCounter, at: at(15)
    )!
    check(partialOfflineSameModel.speedSource == .counter
          && partialOfflineSameModel.headline(plottedAverage: 55.0)?.value == 55.0,
          "Partial offline reply omitting measurement fields preserves counter fallback for burst-only headline")

    // 5) P3: Explicit speed_source=native with null instantaneous fields classifies as native.
    let explicitNativeNull = raw(["reachable": true, "models": [model], "speed_source": "native",
                                  "decode_tps": NSNull(), "phase": NSNull(), "checked_at": stamp(0)])
    check(explicitNativeNull.measurement(at: at(0)) == .native,
          "Explicit speed_source=native classifies as native even with null instantaneous fields")

    // Regression 11 (Round 4 P2s):
    // 1) Bare unreachable speed_source=legacy reply (without models or tps) is usable in SparkStatus.updated and clears native chart.
    let bareOfflineLegacyPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { bareOfflineLegacyPanel.stop() }
    let liveNative71 = SparkStatus.updated(
        after: idle(0, ["running": 1, "phase": "decoding", "decode_tps": 71.0, "decode_at": stamp(0),
                        "speed_source": "native"]),
        previous: nil, at: at(0)
    )!
    bareOfflineLegacyPanel.updateSpark(liveNative71, at: at(0))
    let bareOfflineLegacy = SparkStatus.updated(
        after: raw(["reachable": false, "speed_source": "legacy", "checked_at": stamp(15)]),
        previous: liveNative71, at: at(15)
    )!
    bareOfflineLegacyPanel.updateSpark(bareOfflineLegacy, at: at(15))
    bareOfflineLegacyPanel.checkCard.now = at(15)
    check(bareOfflineLegacy.speedSource == .legacy && bareOfflineLegacy.measurement(at: at(15)) == .legacy
          && bareOfflineLegacyPanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty,
          "Bare unreachable speed_source=legacy reply updates status and clears native chart")

    // 2) Clock-skewed live reading stamped +5s at local 0 is not double-counted as a burst stamped +5s at local 15.
    let skewPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { skewPanel.stop() }
    skewPanel.updateSpark(idle(5, ["running": 1, "phase": "decoding", "decode_tps": 60.0, "decode_at": stamp(5),
                                   "speed_source": "counter"]), at: at(0))
    skewPanel.updateSpark(idle(15, ["speed_source": "counter", "recent_decode_tps": 60.0, "recent_at": stamp(5)]),
                          at: at(15))
    skewPanel.checkCard.now = at(15)
    check(skewPanel.checkCard.sparkSamples.compactMap { $0.value } == [60],
          "Clock-skewed live reading stamped +5s is not double-counted as a burst stamped +5s: \(skewPanel.checkCard.sparkSamples.compactMap { $0.value })")

    // Regression 12 (Round 5 P2s):
    // 1) Explicit native -> counter engine switch on the same model clears chart and drops old native speed.
    let engineSwitchPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { engineSwitchPanel.stop() }
    let native71 = SparkStatus.updated(
        after: idle(0, ["models": [model], "running": 1, "phase": "decoding", "decode_tps": 71.0,
                        "decode_at": stamp(0), "tps": 71.0, "tps_at": stamp(0), "speed_source": "native"]),
        previous: nil, at: at(0)
    )!
    engineSwitchPanel.updateSpark(native71, at: at(0))
    let counterAfterNative = SparkStatus.updated(
        after: idle(15, ["models": [model], "speed_source": "counter"]),
        previous: native71, at: at(15)
    )!
    engineSwitchPanel.updateSpark(counterAfterNative, at: at(15))
    engineSwitchPanel.checkCard.now = at(15)
    check(counterAfterNative.tps == nil && counterAfterNative.headline() == nil
          && engineSwitchPanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty,
          "Explicit native -> counter switch on the same model clears chart and does not carry 71 tok/s")

    // 2) Explicit tps: null with speed_source: counter (without active-decode fields) clears stale speed reachable and offline.
    let counter42 = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 8,
                    "speed_source": "counter", "tps": 42.0, "tps_at": stamp(0), "checked_at": stamp(0)]),
        previous: nil, at: at(0)
    )!
    let reachableNullTps = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 8,
                    "speed_source": "counter", "tps": NSNull(), "checked_at": stamp(15)]),
        previous: counter42, at: at(15)
    )!
    let offlineNullTps = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "speed_source": "counter", "tps": NSNull(),
                    "checked_at": stamp(15)]),
        previous: counter42, at: at(15)
    )!
    check(reachableNullTps.tps == nil && reachableNullTps.headline() == nil
          && offlineNullTps.tps == nil && offlineNullTps.headline() == nil,
          "Explicit tps: null with speed_source=counter (without active-decode fields) clears stale 42 reachable and offline")

    // Regression 13 (Round 6 P2s & P3):
    // 1) Same-mode counter engine switch (llama.cpp -> vLLM on same model) with complete explicit telemetry reset clears chart.
    let sameModeResetPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { sameModeResetPanel.stop() }
    let llamaCounter = idle(0, ["models": [model], "running": 1, "phase": "decoding", "decode_tps": 71.0,
                                "decode_at": stamp(0), "active_avg_tps": 71.0, "active_samples": 1,
                                "last_active_avg_tps": 71.0, "last_active_at": stamp(0), "tps": 71.0,
                                "tps_at": stamp(0), "speed_source": "counter"])
    sameModeResetPanel.updateSpark(llamaCounter, at: at(0))
    let vllmReset = idle(15, ["models": [model], "speed_source": "counter", "tps": NSNull(),
                              "active_avg_tps": NSNull(), "active_samples": 0, "last_active_avg_tps": NSNull(),
                              "clean_avg_tps": NSNull(), "last_clean_avg_tps": NSNull()])
    sameModeResetPanel.updateSpark(vllmReset, at: at(15))
    sameModeResetPanel.checkCard.now = at(15)
    check(sameModeResetPanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty
          && vllmReset.headline() == nil,
          "Same-mode counter engine switch explicit telemetry reset clears prior chart so 71 does not return")

    // 2) Source provenance survives an intermediate reply omitting speed_source (and cache), blocking native -> omitted -> counter carry.
    let omittedSourceMiddle = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "phase": "idle", "checked_at": stamp(15)]),
        previous: native71, at: at(15)
    )!
    let cachedOmittedSource = try cached(omittedSourceMiddle)
    let counterOmittedTps = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(30)]),
        previous: cachedOmittedSource, at: at(30)
    )!
    check(omittedSourceMiddle.tps == 71 && counterOmittedTps.tps == nil && counterOmittedTps.headline() == nil,
          "Carried speed provenance survives intermediate reply omitting speed_source and cache so counter idle drops 71")
    // P3: Direct native -> counter switch with tps omitted (not null) also drops carried 71.
    let directCounterOmittedTps = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(15)]),
        previous: native71, at: at(15)
    )!
    check(directCounterOmittedTps.tps == nil && directCounterOmittedTps.headline() == nil,
          "Direct native -> counter switch with omitted tps does not inherit 71")

    // 3) Delayed burst at 15 arriving at 45 after live decoding at 30 inserts trailing break before 30.
    let bridgePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { bridgePanel.stop() }
    bridgePanel.updateSpark(idle(30, ["running": 1, "phase": "decoding", "decode_tps": 80.0, "decode_at": stamp(30),
                                      "speed_source": "counter"]), at: at(30))
    bridgePanel.updateSpark(idle(45, ["speed_source": "counter", "recent_decode_tps": 54.0, "recent_at": stamp(15)]),
                            at: at(45))
    bridgePanel.checkCard.now = at(45)
    let bridged = bridgePanel.checkCard.sparkSamples
    check(bridged.contains(where: { $0.at == at(15) && $0.value == 54 })
          && bridged.contains(where: { $0.at > at(15) && $0.at < at(30) && $0.value == nil })
          && bridged.contains(where: { $0.at == at(30) && $0.value == 80 }),
          "Delayed burst at 15 arriving at 45 inserts trailing break before live decode at 30: \(bridged.map { ($0.at.timeIntervalSince(base), $0.value) })")

    // Regression 14 (Round 7 P2s):
    // 1) Incomplete reply declaring only tps: null and last_active_avg_tps: null (omitting other averages) does NOT erase chart.
    let partialKeepPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { partialKeepPanel.stop() }
    partialKeepPanel.updateSpark(llamaCounter, at: at(0))
    let partialTwoNulls = raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                               "speed_source": "counter", "tps": NSNull(), "last_active_avg_tps": NSNull(),
                               "checked_at": stamp(15)])
    partialKeepPanel.updateSpark(partialTwoNulls, at: at(15))
    partialKeepPanel.checkCard.now = at(15)
    check(partialKeepPanel.checkCard.sparkSamples.compactMap { $0.value } == [71],
          "Partial reply omitting three averages does not erase chart history")

    // 2) Counter engine switch whose first new reading is prefill-only clears the prior decode series.
    let prefillResetPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { prefillResetPanel.stop() }
    prefillResetPanel.updateSpark(llamaCounter, at: at(0))
    let prefillOnlyAfterSwitch = idle(15, ["models": [model], "running": 1, "phase": "prefilling",
                                           "decode_tps": 0.0, "prefill_tps": 420.0, "decode_at": stamp(15),
                                           "speed_source": "counter", "tps": NSNull(),
                                           "active_avg_tps": NSNull(), "active_samples": 0,
                                           "last_active_avg_tps": NSNull(), "clean_avg_tps": NSNull(),
                                           "last_clean_avg_tps": NSNull()])
    prefillResetPanel.updateSpark(prefillOnlyAfterSwitch, at: at(15))
    prefillResetPanel.checkCard.now = at(15)
    let prefillPoints = prefillResetPanel.checkCard.sparkSamples.compactMap(\.value)
    check(prefillPoints.isEmpty,
          "Prefill-only reading after counter engine switch clears the prior 71 decode series: \(prefillPoints)")

    // 3) Cached provenance (omitted speed_source with carriedSpeedSource == .native) clears chart on counter idle reply.
    let provPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { provPanel.stop() }
    let omittedNativeLive = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 1, "waiting": 0, "lanes_total": 4,
                    "phase": "decoding", "decode_tps": 71.0, "decode_at": stamp(15), "checked_at": stamp(15)]),
        previous: native71, at: at(15)
    )!
    let cachedOmittedNativeLive = try cached(omittedNativeLive)
    provPanel.updateSpark(cachedOmittedNativeLive, at: at(15))
    let counterIdleAfterCached = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(30)]),
        previous: cachedOmittedNativeLive, at: at(30)
    )!
    provPanel.updateSpark(counterIdleAfterCached, at: at(30))
    provPanel.checkCard.now = at(30)
    check(counterIdleAfterCached.tps == nil && provPanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty,
          "Cached native provenance clears chart when counter idle reply arrives")

    // 4) Two delayed bursts (10 at time 30, then 25 at time 45) stay separated by an idle break between 10 and 25.
    let twoDelayedPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { twoDelayedPanel.stop() }
    twoDelayedPanel.updateSpark(idle(30, ["speed_source": "counter", "recent_decode_tps": 50.0, "recent_at": stamp(10)]),
                                at: at(30))
    twoDelayedPanel.updateSpark(idle(45, ["speed_source": "counter", "recent_decode_tps": 62.0, "recent_at": stamp(25)]),
                                at: at(45))
    twoDelayedPanel.checkCard.now = at(45)
    let twoDelayed = twoDelayedPanel.checkCard.sparkSamples
    check(twoDelayed.contains(where: { $0.at == at(10) && $0.value == 50 })
          && twoDelayed.contains(where: { $0.at > at(10) && $0.at < at(25) && $0.value == nil })
          && twoDelayed.contains(where: { $0.at == at(25) && $0.value == 62 }),
          "Two delayed bursts at 10 and 25 stay separated by an idle break: \(twoDelayed.map { ($0.at.timeIntervalSince(base), $0.value) })")

    // Regression 15 (Round 8 P2s):
    // 1) Partial two-null current-contract reply WITHOUT speed_source does not classify as legacy or erase chart.
    let partialNoSourcePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { partialNoSourcePanel.stop() }
    partialNoSourcePanel.updateSpark(llamaCounter, at: at(0))
    let partialTwoNullsNoSource = raw(["reachable": true, "models": [model], "running": 0, "waiting": 0,
                                       "lanes_total": 4, "tps": NSNull(), "last_active_avg_tps": NSNull(),
                                       "checked_at": stamp(15)])
    partialNoSourcePanel.updateSpark(partialTwoNullsNoSource, at: at(15))
    partialNoSourcePanel.checkCard.now = at(15)
    check(partialTwoNullsNoSource.measurement(at: at(15)) == nil
          && partialNoSourcePanel.checkCard.sparkSamples.compactMap { $0.value } == [71],
          "Partial two-null reply without speed_source preserves counter chart instead of classifying as legacy")

    // 2) Unbacked active_avg_tps (omitted active_samples) normalized to nil does NOT count as explicit JSON null reset,
    // even after caching.
    let invalidAvgPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { invalidAvgPanel.stop() }
    invalidAvgPanel.updateSpark(llamaCounter, at: at(0))
    let unbackedAvgReply = raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                                "speed_source": "counter", "tps": NSNull(), "active_avg_tps": 71.0,
                                "last_active_avg_tps": NSNull(), "clean_avg_tps": NSNull(),
                                "last_clean_avg_tps": NSNull(), "checked_at": stamp(15)])
    let cachedUnbacked = try cached(unbackedAvgReply)
    invalidAvgPanel.updateSpark(cachedUnbacked, at: at(15))
    invalidAvgPanel.checkCard.now = at(15)
    check(!unbackedAvgReply.isExplicitTelemetryReset(at: at(15))
          && !cachedUnbacked.isExplicitTelemetryReset(at: at(15))
          && invalidAvgPanel.checkCard.sparkSamples.compactMap { $0.value } == [71],
          "Unbacked active_avg_tps dropped on decode does not trigger a false telemetry reset, even after caching")

    // 3) Older native feed (no speed_source) infers native provenance and does not leak 71 into counter idle mode.
    let olderNativePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { olderNativePanel.stop() }
    let olderNative71 = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 1, "waiting": 0, "lanes_total": 4,
                    "phase": "decoding", "decode_tps": 71.0, "decode_at": stamp(0), "tps": 71.0,
                    "tps_at": stamp(0), "checked_at": stamp(0)]),
        previous: nil, at: at(0)
    )!
    olderNativePanel.updateSpark(olderNative71, at: at(0))
    let counterAfterOlderNative = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(15)]),
        previous: olderNative71, at: at(15)
    )!
    olderNativePanel.updateSpark(counterAfterOlderNative, at: at(15))
    olderNativePanel.checkCard.now = at(15)
    check(olderNative71.speedSourceIdentity == .native && counterAfterOlderNative.tps == nil
          && counterAfterOlderNative.headline() == nil
          && olderNativePanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty,
          "Older native feed without speed_source infers native provenance and does not leak 71 into counter mode")

    // Regression 16 (Round 9 P2s):
    // 1) Older native 71 -> failed fetch -> counter idle drops 71 because offline preserves native provenance.
    let failedAfterOlderNative = SparkStatus.updated(after: nil, previous: olderNative71, at: at(10))!
    let counterAfterFailedNative = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(20)]),
        previous: failedAfterOlderNative, at: at(20)
    )!
    check(failedAfterOlderNative.speedSourceIdentity == .native && counterAfterFailedNative.tps == nil
          && counterAfterFailedNative.headline() == nil,
          "Failed fetch preserves older-native provenance so subsequent counter idle drops 71")

    // 2) Counter -> older native 71 -> counter idle detects switches on both transitions.
    let olderNativeAfterCounter = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 1, "waiting": 0, "lanes_total": 4,
                    "phase": "decoding", "decode_tps": 71.0, "decode_at": stamp(15), "tps": 71.0,
                    "tps_at": stamp(15), "checked_at": stamp(15)]),
        previous: counter42, at: at(15)
    )!
    let counterReturnAfterNative = SparkStatus.updated(
        after: raw(["reachable": true, "models": [model], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(30)]),
        previous: olderNativeAfterCounter, at: at(30)
    )!
    check(olderNativeAfterCounter.speedSourceIdentity == .native && counterReturnAfterNative.tps == nil
          && counterReturnAfterNative.headline() == nil,
          "Affirmative native telemetry overrides carried counter identity so counter return drops 71")

    // 3) Unreachable same-model reply with only unbacked active_avg_tps: 71 (no JSON nulls) still carries counter 42.
    let offlineUnbackedOnly = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "active_avg_tps": 71.0, "checked_at": stamp(15)]),
        previous: counter42, at: at(15)
    )!
    check(offlineUnbackedOnly.tps == 42 && offlineUnbackedOnly.speedSource == .counter
          && offlineUnbackedOnly.headline()?.value == 42,
          "Unreachable reply with only unbacked active_avg_tps (no JSON nulls) preserves carried counter 42")

    // Regression 17 (Round 10 P2s):
    // 1) Carried counter average in an unreachable clean_avg_tps: null reply keeps .counter provenance (not .native).
    let cleanNullOffline = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "clean_avg_tps": NSNull(), "checked_at": stamp(15)]),
        previous: llamaCounter, at: at(15)
    )!
    let cachedCleanNullOffline = try cached(cleanNullOffline)
    let nativeAfterCleanNull = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "speed_source": "native", "checked_at": stamp(30)]),
        previous: cachedCleanNullOffline, at: at(30)
    )!
    check(cleanNullOffline.speedSourceIdentity == .counter && cachedCleanNullOffline.speedSourceIdentity == .counter
          && nativeAfterCleanNull.lastActiveAvgTps == nil && nativeAfterCleanNull.headline() == nil,
          "Carried counter average keeps .counter provenance through offline and cache and does not bleed into native")

    // 2) Unreachable reply with only unbacked active_avg_tps preserves burst-only counter fallback for chart-only 55.
    let burstOfflineUnbacked = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "active_avg_tps": 71.0, "checked_at": stamp(15)]),
        previous: burstOnlyCounter, at: at(15)
    )!
    check(burstOfflineUnbacked.speedSource == .counter
          && burstOfflineUnbacked.headline(plottedAverage: 55.0)?.value == 55.0,
          "Unreachable reply with only unbacked active_avg_tps preserves burst-only counter fallback 55")

    // 3) Source switch onto an unnamed counter reading still remembers Model A identity so Model B drops 42.
    let unnamedCounterAfterNative = SparkStatus.updated(
        after: raw(["reachable": true, "running": 0, "waiting": 0, "lanes_total": 4, "speed_source": "counter",
                    "tps": 42.0, "tps_at": stamp(15), "checked_at": stamp(15)]),
        previous: native71, at: at(15)
    )!
    let modelBCounterAfterSourceSwitch = SparkStatus.updated(
        after: raw(["reachable": true, "models": [secondModel], "running": 0, "waiting": 0, "lanes_total": 4,
                    "speed_source": "counter", "checked_at": stamp(30)]),
        previous: unnamedCounterAfterNative, at: at(30)
    )!
    check(unnamedCounterAfterNative.models.isEmpty && unnamedCounterAfterNative.modelIdentity == [model]
          && modelBCounterAfterSourceSwitch.tps == nil && modelBCounterAfterSourceSwitch.headline() == nil,
          "Source switch onto unnamed counter reply retains Model A identity so Model B does not inherit 42")

    // Regression 18 (Round 11 P2s):
    // 1) Fresh unreachable explicit five-null counter engine reset clears retained chart so 71 does not survive.
    let offlineResetPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { offlineResetPanel.stop() }
    offlineResetPanel.updateSpark(llamaCounter, at: at(0))
    let offlineCounterReset = SparkStatus.updated(
        after: raw(["reachable": false, "models": [model], "speed_source": "counter", "tps": NSNull(),
                    "active_avg_tps": NSNull(), "active_samples": 0, "last_active_avg_tps": NSNull(),
                    "clean_avg_tps": NSNull(), "last_clean_avg_tps": NSNull(), "checked_at": stamp(15)]),
        previous: llamaCounter, at: at(15)
    )!
    offlineResetPanel.updateSpark(offlineCounterReset, at: at(15))
    offlineResetPanel.checkCard.now = at(15)
    check(offlineCounterReset.isExplicitTelemetryReset(at: at(15))
          && offlineCounterReset.headline() == nil
          && offlineResetPanel.checkCard.sparkSamples.compactMap({ $0.value }).isEmpty,
          "Fresh unreachable five-null counter engine reset clears prior chart and drops 71")

    // 2) Explicit speed_source=native with running=1 and plain tps=42 (no active-decode keys) does not plot or average 42.
    let explicitNativePlainTps = raw(["reachable": true, "models": [model], "running": 1, "waiting": 0,
                                      "lanes_total": 4, "speed_source": "native", "tps": 42.0,
                                      "tps_at": stamp(0), "checked_at": stamp(0)])
    check(explicitNativePlainTps.hasActiveDecodeFields && explicitNativePlainTps.chartPoint(at: at(0)) == nil
          && explicitNativePlainTps.headline(plottedAverage: 42.0) == nil,
          "Explicit speed_source=native with plain tps=42 is treated as current contract and never plots or averages 42")

    let delayPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { delayPanel.stop() }
    delayPanel.updateSpark(idle(30, ["running": 1, "phase": "decoding", "decode_tps": 80.0, "decode_at": stamp(30),
                                     "speed_source": "counter"]), at: at(30))
    delayPanel.updateSpark(idle(20, ["decode_at": stamp(20), "speed_source": "counter",
                                     "recent_decode_tps": 50.0, "recent_at": stamp(15)]), at: at(45))
    delayPanel.checkCard.now = at(45)
    let delayed = delayPanel.checkCard.sparkSamples
    check(delayed.map { $0.value } == [50, nil, 80] && delayed.map(\.at) == [at(15), at(20), at(30)],
          "Delayed idle reading at 20 with burst at 15 inserts trailing break chronologically before live decode at 30: \(delayed.map { ($0.at.timeIntervalSince(base), $0.value) })")

    // Regression 9 (Round 2 P2 #4): Explicit speed_source=legacy with idle phase clears native chart speeds.
    let legacySwitchPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { legacySwitchPanel.stop() }
    legacySwitchPanel.updateSpark(idle(0, ["running": 1, "phase": "decoding", "decode_tps": 71.0, "decode_at": stamp(0),
                                           "speed_source": "native"]), at: at(0))
    let legacyReply = idle(15, ["speed_source": "legacy", "phase": "idle", "tps": 21.0, "tps_at": stamp(15),
                                "decode_tps": NSNull(), "active_avg_tps": NSNull(), "last_active_avg_tps": NSNull(),
                                "clean_avg_tps": NSNull(), "last_clean_avg_tps": NSNull()])
    legacySwitchPanel.updateSpark(legacyReply, at: at(15))
    legacySwitchPanel.checkCard.now = at(15)
    let legacyPlot = legacySwitchPanel.checkCard.sparkSamples.compactMap { $0.value }
    check(legacyReply.measurement(at: at(15)) == .legacy && legacyPlot.isEmpty
          && legacyReply.headline()?.value == 21 && legacyReply.headline()?.source == .lastReading,
          "Explicit speed_source=legacy with idle phase classifies as legacy, clears native chart, and shows 21: \(legacyPlot)")
}

@MainActor
private func renderStates(_ states: [(String, SparkStatus, Date)], in directory: URL) throws {
    for (dark, scheme) in [(true, "dark"), (false, "light")] {
        var bubbles: [NSBitmapImageRep] = []
        var tiles: [NSBitmapImageRep] = []
        var narrow: [NSBitmapImageRep] = []
        var zooms: [NSBitmapImageRep] = []
        var tips: [NSBitmapImageRep] = []
        for (name, raw, now) in states {
            // A reply is as fresh as the moment it is drawn, except the one that is meant to be offline.
            var status = raw
            if name != "stale", raw.reachable, raw.isStale(at: now) || raw.checkedAt != now {
                var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(raw)) as! [String: Any]
                object["checked_at"] = UsageDate.format(now)
                object["decode_at"] = UsageDate.format(now)
                status = try JSONDecoder().decode(SparkStatus.self, from: JSONSerialization.data(withJSONObject: object))
            }
            func account(_ name: String, _ provider: UsageReading.Provider) -> UsageReading {
                UsageReading(label: name, provider: provider, duration: 7 * 86400, used: 38,
                             resetsAt: now + 5 * 86400, observedAt: now, stateIsOK: true,
                             account: name, isWeekly: true)
            }
            var samples: [SparkSample] = []
            for index in 0..<(status.headline() == nil ? 0 : 40) {
                let offset: TimeInterval = Double(index - 39) * 15 - 420
                samples.append(SparkSample(at: now.addingTimeInterval(offset), value: Double(52 + (index * 7) % 23)))
            }
            let reading = account("Codex", .codex)
            for available in [CGFloat(650), 120] {
                let dock = DockLocation(frame: NSRect(x: available + 12, y: 4, width: 400, height: 50),
                                        orientation: .bottom, screenFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                        backingScale: 2)
                let placement = BubblePanel.placement(at: dock, previous: nil, readings: [reading], hasSpark: true)
                let meters = UsageMetersView(frame: NSRect(origin: .zero, size: placement.frame.size))
                meters.theme = .ticks
                meters.stage = placement.stage
                meters.now = now
                meters.readings = [reading]
                meters.spark = status
                let values = samples.compactMap { $0.value }
                meters.sparkAverage = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
                bubbles.append(render(meters, dark: dark))
            }
            func card(_ readings: [UsageReading]) -> HoverCardPanel {
                let hover = HoverCardPanel()
                hover.card.now = now
                hover.update(readings, spark: status, sparkSamples: samples)
                _ = hover.size(maxWidth: 800, maxHeight: 700)
                return hover
            }
            let three = card([reading, account("Claude", .claude), account("Work", .feed(colorHex: "#D9923F"))])
            narrow.append(render(three.card, dark: dark))
            let hover = card([reading])
            tiles.append(render(hover.card, dark: dark))
            hover.card.zoomTo(.spark)
            hover.card.frame.size = hover.card.fit(maxWidth: 644)
            zooms.append(render(hover.card, dark: dark))
            if ["throttled", "pre-contract"].contains(name) {
                let chart = hover.card.zoomChart(.spark)
                hover.card.scrub = NSPoint(x: chart.minX + chart.width * 0.62, y: chart.midY)
                tips.append(render(hover.card, dark: dark))
            }
        }
        let palette = DocksidePalette(dark: dark)
        let amber = (bubbles + tiles + narrow + zooms + tips).map { image in
            let whole = NSRect(origin: .zero, size: image.size)
            return amberCount(image, palette.amber, in: whole) + amberCount(image, palette.legible(palette.amber), in: whole)
        }
        check(amber.allSatisfy { $0 == 0 },
              "No amber on any bubble, tile, zoom or tooltip with mixed and prefill replies (\(scheme)): \(amber)")
        try writeSheet(bubbles, columns: 2, name: "states-bubbles-\(scheme)", to: directory)
        try writeSheet(tiles, columns: 3, name: "states-tiles-\(scheme)", to: directory)
        try writeSheet(narrow, columns: 3, name: "states-narrow-\(scheme)", to: directory)
        for (index, part) in ["a", "b", "c", "d", "e", "f"].enumerated() where index * 4 < zooms.count {
            try writeSheet(Array(zooms.dropFirst(index * 4).prefix(4)), columns: 2,
                           name: "states-zoom-\(part)-\(scheme)", to: directory)
        }
        try writeSheet(tips, columns: 2, name: "states-tooltip-\(scheme)", to: directory)
    }
}

@main
private struct SparkCellCheck {
    @MainActor static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let url: URL
        var listener: NWListener?
        var session: URLSession?
        do {
            let server = try await SparkFixture.listen()
            listener = server
            url = URL(string: "http://127.0.0.1:\(server.port!.rawValue)/api/usage")!
            print("Spark fixture -> loopback HTTP")
        } catch NWError.posix(let error) where error == .EPERM || error == .EACCES {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SparkFixtureProtocol.self]
            session = URLSession(configuration: config)
            url = URL(string: "http://127.0.0.1:1/api/usage")!
            print("Spark fixture -> URLProtocol (loopback socket denied: \(error))")
        }
        defer {
            listener?.cancel()
            session?.invalidateAndCancel()
        }
        let (busy, eight, offline) = await checkPolling(url: url, session: session)
        try checkRendering(busy: busy, eight: eight, offline: offline, in: directory)
        try checkActiveDecodeContract(in: directory)
        try await checkSourcesAndRedraws(url: url, session: session, in: directory)
        try await checkResetsNullsAndCounts(url: url, session: session, in: directory)
        try checkAdaptiveSpark(in: directory)
        if failures > 0 { exit(1) }
        print("Spark cell checks passed")
    }
}
