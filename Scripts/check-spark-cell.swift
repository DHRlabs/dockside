import AppKit
import Network
import os

private final class FixtureDefaults: UserDefaults {
    var sparkURL: URL?

    override func string(forKey defaultName: String) -> String? {
        defaultName == "SparkStatusURL" ? sparkURL?.absoluteString : nil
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
        precondition(method == "GET" && path == "/api/usage", "Unexpected Spark request: \(method ?? "-") \(path ?? "-")")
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
        case .disconnect:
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
    check(!SparkDrawing.accessibilityText(offline, at: Date()).contains("tokens per second")
          && SparkDrawing.accessibilityText(two, at: Date()).contains("tokens per second"),
          "VoiceOver announces the speed only while Spark is reachable")

    // A successful snapshot whose own checked_at is older than the freshness window stops showing activity.
    let live = await poll(.spark(models: hostedModels, lanesTotal: 8, checkedAt: "2026-12-12T17:00:00Z"))!
    precondition(live.reachable && live.running == 2)
    let stalled = await poll(.spark(models: hostedModels, lanesTotal: 8, checkedAt: "2026-12-12T17:00:00Z"),
                             clockAt: UsageDate.parse("2026-12-12T17:10:00Z")!)!
    check(!stalled.reachable && stalled.running == 0 && stalled.waiting == 0 && stalled.stateText(at: Date()) == "offline",
          "A snapshot stalled for ten minutes shows offline, not live activity")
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
private func render(_ view: NSView, dark: Bool) -> NSBitmapImageRep {
    let width = Int(ceil(view.bounds.width))
    let height = Int(ceil(view.bounds.height))
    let scale = 4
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
                check(speeds[0].tiffRepresentation == speeds[1].tiffRepresentation,
                      "Offline \(name) bubble draws -- instead of the last speed (\(scheme))")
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
            MinuteSamples<Double?>.Sample(at: now.addingTimeInterval(Double($0 - 4) * 12), value: Double($0 + 9))
        }
        hover.card.now = now
        hover.update([readings[3]], spark: eight, sparkSamples: samples)
        let size = hover.size(maxWidth: 800, maxHeight: 600)
        let image = render(hover.card, dark: dark)
        try write(image, name: "hover-\(scheme)", to: directory)
        let info = hover.card.accessibilityValue() as? String ?? ""
        check(info.contains(model) && info.contains("8") && info.contains("last 30 minutes"),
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
            "clean_samples": clean == nil ? 0 : 30, "mixed_avg_tps": value(mixed),
            "mixed_avg_lane_tps": value(mixed.map { $0 / 4 }), "mixed_samples": mixed == nil ? 0 : 12,
            "mixed_avg_prefill_tps": value(prefill), "prefill_avg_tps": value(prefill.map { $0 - 20 }),
            "prefill_samples": prefill == nil ? 0 : 18, "prefill_share_pct": share as Any? ?? NSNull(),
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
    check(mixed.isLiveDecoding(at: at(15)) && mixed.bubbleStateText(at: at(15)) == "Prefill-throttled"
          && mixed.bubbleStateText(at: at(15), short: true) == "Throttled", "Mixed reads Prefill-throttled and counts as decoding")
    check(decoding.headline()?.label == "Avg with prefill" && decoding.prefillDetails.isEmpty,
          "A Ladder without the split fields labels its active average Avg with prefill and adds no details")
    let prefilling = native(at: 30, running: 2, decode: 0, prefill: 742.9, phase: "prefilling", average: 60, last: 60,
                            lastAt: 15)
    check(!prefilling.isLiveDecoding(at: at(30)) && prefilling.bubbleStateText(at: at(30)) == "Prefilling"
          && prefilling.headline()?.value == 60, "Prefill-only is not decoding and keeps the active average")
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
    check(carriedPrefill.bubbleStateText(at: at(4000)) == "Prefilling · 1h"
          && carriedPrefill.bubbleStateText(at: at(4000), short: true) == "Prefill · 1h",
          "A carried average keeps its age while prefilling")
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
          && unknown.bubbleStateText(at: at(60)) == "4 of 4 busy",
          "A positive decode with no prefill number is not called decoding")
    let noRunning = native(at: 0, running: 0, waiting: 0, decode: 66, prefill: 0, phase: "decoding", average: 66, last: 66)
    let noRunningAfter = SparkStatus.updated(after: noRunning, previous: nil, at: at(0))!
    check(noRunningAfter.isLiveDecoding(at: at(0)) && noRunningAfter.idleSince == nil
          && noRunningAfter.stateText(at: at(0)) == "1 of 4 busy" && SparkLanes(noRunningAfter, setting: 0).lit == 1,
          "Decoding is derived from phase, not the running count: one lane lit, never idle")

    // 4. Offline keeps the last average and its age; a legacy-health Ladder is not mistaken for a native one.
    let lost = SparkStatus.updated(after: nil, previous: idle, at: at(4000))!
    let partial = SparkStatus.updated(after: decodeJSON(["reachable": false, "tps": 9.5]), previous: idle, at: at(4000))!
    for status in [lost, partial] {
        check(!status.reachable && status.headline()?.value == 60 && status.headline()?.source == .lastAverage
              && status.headline()?.at == at(15) && status.bubbleStateText(at: at(4000)) == "offline · 1h",
              "Offline keeps the last average and last_active_at")
    }
    let legacyHealth = decodeJSON([
        "reachable": true, "models": [model], "tps": 40.0, "tps_at": stamp(0), "running": 2, "waiting": 0,
        "lanes_total": 4, "lanes_ours": 2, "checked_at": stamp(0), "decode_tps": NSNull(), "prefill_tps": NSNull(),
        "phase": NSNull(), "decode_at": NSNull(), "active_avg_tps": NSNull(), "active_samples": 0,
        "active_window_s": 3600, "last_active_avg_tps": NSNull(), "last_active_at": NSNull()
    ])
    check(!legacyHealth.hasActiveDecodeFields && legacyHealth.headline(plottedAverage: 30)?.value == 30
          && legacyHealth.headline()?.source == .lastReading && legacyHealth.headline()?.label == "Last reading",
          "Legacy health falls back to Dockside's plotted average, then the last reading under its own label")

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

    // Pass 2. Every split field decodes, survives the feed cache's round trip, and sets the headline.
    let throttled = native(at: 15, waiting: 4, decode: 10.4, prefill: 812, phase: "mixed", average: 55, last: 55,
                           split: split(clean: 71, mixed: 10.4, prefill: 640, share: 35, lastClean: 71, tokens: 182_400))
    check(throttled.cleanAvgTps == 71 && throttled.cleanAvgLaneTps == 17.75 && throttled.cleanSamples == 30
          && throttled.mixedAvgTps == 10.4 && throttled.mixedAvgLaneTps == 2.6 && throttled.mixedSamples == 12
          && throttled.mixedAvgPrefillTps == 640 && throttled.prefillAvgTps == 620 && throttled.prefillSamples == 18
          && throttled.prefillSharePct == 35 && throttled.lastCleanAvgTps == 71 && throttled.lastCleanAt == at(0)
          && throttled.waitingPromptTokens == 182_400, "Every Pass 2 field decodes")
    let cached = try JSONDecoder().decode(SparkStatus.self, from: JSONEncoder().encode(throttled))
    check(cached == throttled, "The Pass 2 fields survive the cache round trip")
    check(throttled.headline()?.value == 71 && throttled.headline()?.label == "Avg decoding"
          && throttled.laneAverage == 17.75 && throttled.speedText == SparkStatus.speedString(71),
          "The headline is the clean average, never the blended one")
    let line = "decode \(SparkStatus.speedString(10.4)) tok/s · prefill \(SparkStatus.speedString(812)) tok/s"
    check(throttled.prefillLine(at: at(15)) == line, "Prefill shows one compact line: \(throttled.prefillLine(at: at(15)) ?? "-")")
    check(throttled.prefillDetails.map(\.label) == ["With prefill", "Prefill avg", "Prefill share", "Waiting prompt"]
          && throttled.prefillDetails.map(\.value).prefix(3) == ["\(SparkStatus.speedString(10.4)) tok/s",
                                                                "\(SparkStatus.speedString(640)) tok/s", "35%"],
          "Details give the with-prefill average, its prefill rate, the share and waiting tokens: \(throttled.prefillDetails)")
    let prefillOnly = native(at: 30, running: 2, decode: 0, prefill: 742.9, phase: "prefilling", average: 55, last: 55,
                             lastAt: 15, split: split(clean: 71, mixed: nil, lastClean: 71))
    check(prefillOnly.prefillLine(at: at(30)) == "decode -- tok/s · prefill \(SparkStatus.speedString(742.9)) tok/s"
          && prefillOnly.headline()?.value == 71 && !prefillOnly.prefillDetails.contains { $0.label == "Waiting prompt" },
          "Prefill-only dashes the decode rate; no waiting tokens row without the field")
    let cleanDecoding = native(at: 0, decode: 72, prefill: 0, phase: "decoding", average: 66, last: 66,
                               split: split(clean: 71, mixed: nil, share: 0, lastClean: 71))
    check(cleanDecoding.prefillLine(at: at(0)) == nil && throttled.prefillLine(at: at(200)) == nil
          && throttled.prefillLine(at: at(90)) == nil, "No prefill line without live prefill, or once the reading is old")
    let onlyMixed = native(at: 15, decode: 10.4, prefill: 812, phase: "mixed", average: 10.4, last: 10.4,
                           split: split(clean: nil, mixed: 10.4, prefill: 640, share: 100, lastClean: 71))
    check(onlyMixed.headline()?.value == 10.4 && onlyMixed.headline()?.label == "Avg with prefill"
          && onlyMixed.laneAverage == 2.6 && !onlyMixed.prefillDetails.contains { $0.label == "With prefill" },
          "With no clean samples the active average is labelled Avg with prefill and not repeated")
    let emptied = native(at: 4000, running: 0, waiting: 0, decode: 0, prefill: 0, phase: "idle", average: nil, last: 55,
                         lastAt: 15, split: split(clean: nil, mixed: nil, lastClean: 71, lastCleanAt: 0))
    check(emptied.headline()?.value == 71 && emptied.headline()?.source == .lastCleanAverage
          && emptied.headline()?.label == "Avg decoding" && emptied.laneAverage == nil
          && emptied.bubbleStateText(at: at(4000)) == "Idle · 1h",
          "An emptied window shows the last clean average first, with its own age")
    let gone = SparkStatus.updated(after: nil, previous: throttled, at: at(4000))!
    check(!gone.reachable && gone.headline()?.value == 71 && gone.headline()?.source == .lastCleanAverage
          && gone.bubbleStateText(at: at(4000)) == "offline · 1h" && gone.prefillDetails.isEmpty
          && gone.prefillLine(at: at(4000)) == nil, "Offline keeps the last clean average and drops the window's figures")
    let goneSpoken = SparkDrawing.accessibilityText(gone, at: at(4000))
    check(goneSpoken.contains("tokens per second avg decoding from 1 h ago"),
          "VoiceOver gives the offline bubble's last average: \(goneSpoken)")
    let hostile = native(at: 0, decode: 10, prefill: 5, phase: "mixed", average: nil, last: nil, split: [
        "clean_avg_tps": 0, "mixed_avg_tps": -3, "prefill_share_pct": 140, "last_clean_avg_tps": 0,
        "waiting_prompt_tokens": 1e30, "prefill_avg_tps": 0, "clean_samples": 4
    ])
    check(hostile.headline() == nil && hostile.prefillDetails.isEmpty && hostile.prefillSharePct == nil
          && hostile.waitingPromptTokens == nil, "Zero and out-of-range Pass 2 values are dropped")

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

    // 6. The chart plots only decoding samples.
    let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
    defer { panel.stop() }
    let card = panel.checkCard
    for (status, offset) in [(decoding, 0.0), (mixed, 15), (mixed, 20), (prefilling, 30), (idle, 45), (unknown, 60)] {
        card.now = at(offset)
        panel.updateSpark(status, at: at(offset))
    }
    let plotted: [Double?] = card.sparkSamples.map { $0.value }
    check(plotted == [66, 54], "Only decoding samples are plotted; prefill, idle, unknown phase and repeats add nothing: \(plotted)")
    check(card.sparkMixedTimes == [at(15)], "The mixed sample alone is marked on the chart")
    let figures = card.sparkFigures(idle, now: at(45))
    check(figures?.peak == 66 && figures?.average == 60 && figures?.low == 54,
          "Peak, average and low cover only the plotted decoding samples")

    // 7. The zoom tooltip and VoiceOver.
    card.now = at(15)
    panel.updateSpark(throttled, at: at(15))
    card.zoomTo(.spark)
    card.frame.size = card.fit(maxWidth: 644)
    let chart = card.zoomChart(.spark)
    // The plot ends 10 points inside the chart, at "now", where the mixed sample sits.
    let scrub = card.scrubLines(at: NSPoint(x: chart.maxX - 10, y: chart.midY))
    check(["Prefill-throttled", "Avg decoding", "Per lane", "With prefill", "Prefill avg", "Prefill share 35%",
           "Waiting prompt"].allSatisfy { word in scrub.contains { $0.contains(word) } },
          "Spark zoom tooltip reports the clean average and the prefill details: \(scrub)")
    check(!scrub.contains { $0.contains("30 min avg") || $0.contains("chart avg") },
          "A native Ladder's tooltip carries no second, chart-only average")
    let throttledSpoken = card.accessibilityValue() as? String ?? ""
    check(throttledSpoken.contains("Prefill-throttled") && throttledSpoken.contains(line)
          && throttledSpoken.contains("prefill share 35%"), "VoiceOver gives the compact line and details: \(throttledSpoken)")
    card.exitZoom()
    card.now = at(4000)
    panel.updateSpark(carried, at: at(4000))
    let carriedSpoken = card.accessibilityValue() as? String ?? ""
    check(carriedSpoken.contains("60.0 tokens per second last, avg with prefill")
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
    let legacyFigures = legacyPanel.checkCard.sparkFigures(legacyIdle, now: at(0))
    let legacySpoken = legacyPanel.checkCard.accessibilityValue() as? String ?? ""
    check(!legacyIdle.hasActiveDecodeFields && legacyFigures?.average == 50
          && legacySpoken.contains("50.0 tokens per second last"),
          "Older Ladder without active-decode fields averages only its plotted samples: \(legacySpoken)")

    let oldLadder = native(at: 0, decode: 66, prefill: 0, phase: "decoding", average: 62.4, last: 62.4)
    let preContract = legacy(0, tps: 41.8, running: 2)
    try renderStates([
        ("clean", cleanDecoding, at(0)), ("throttled", throttled, at(15)), ("prefilling", prefillOnly, at(30)),
        ("idle", native(at: 45, running: 0, waiting: 0, decode: 0, prefill: 0, phase: "idle", average: 55, last: 55,
                        lastAt: 15, split: split(clean: 71, mixed: 10.4, prefill: 640, share: 35, lastClean: 71)),
         at(345)),
        ("emptied", emptied, at(4000)), ("only-mixed", onlyMixed, at(15)), ("never", never, at(4000)),
        ("offline", gone, at(4000)), ("old-ladder", oldLadder, at(0)), ("pre-contract", preContract, at(0)),
        ("tiny", tiny, at(0))
    ], in: directory)
}

/// Draws each state as the Dock bubble (normal and compact), the overlay tile (two and three columns) and the zoomed
/// card, dark and light.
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
            if raw.reachable, raw.isStale(at: now) || raw.checkedAt != now {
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
                bubbles.append(render(meters, dark: dark))
            }
            // A split window gets six slow samples taken beside prefill.
            let split = status.prefillSharePct != nil
            var samples: [MinuteSamples<Double?>.Sample] = []
            var marked: Set<Date> = []
            for index in 0..<(status.headline() == nil ? 0 : 40) {
                let offset: TimeInterval = Double(index - 39) * 15 - 420
                let date = now.addingTimeInterval(offset)
                var value = Double(52 + (index * 7) % 23)
                if split, index >= 26, index < 32 {
                    value = Double(10 + index % 3)
                    marked.insert(date)
                }
                samples.append(MinuteSamples<Double?>.Sample(at: date, value: value))
            }
            func card(_ readings: [UsageReading]) -> HoverCardPanel {
                let hover = HoverCardPanel()
                hover.card.now = now
                hover.card.sparkMixedTimes = marked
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
        try writeSheet(bubbles, columns: 2, name: "states-bubbles-\(scheme)", to: directory)
        try writeSheet(tiles, columns: 3, name: "states-tiles-\(scheme)", to: directory)
        try writeSheet(narrow, columns: 3, name: "states-narrow-\(scheme)", to: directory)
        for (index, part) in ["a", "b", "c"].enumerated() {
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
        if failures > 0 { exit(1) }
        print("Spark cell checks passed")
    }
}
