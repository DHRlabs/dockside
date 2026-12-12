import AppKit
import Network
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let selectedTheme: DocksideTheme = .ticks
    let selectedTemperatureUnit: TemperatureUnit = .system

    @objc func toggleOpenAtLogin(_ sender: NSMenuItem) {}
    @objc func selectTheme(_ sender: NSMenuItem) {}
    @objc func selectTemperatureUnit(_ sender: NSMenuItem) {}
}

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
    let poller = SparkPoller(defaults: defaults, session: session) { latest = $0 }
    poller.start()
    defer { poller.stop() }
    var timer = await waitForPoll(poller)
    precondition(latest == nil && SparkFixture.requests == 1, "The initial HTTP error should keep Spark hidden")

    func poll(_ reply: Reply) async -> SparkStatus? {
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
    precondition(SparkDrawing.hoverDetails(two) == ["\(model) · 1 waiting", secondModel])

    let offline = await poll(.spark(reachable: false, models: hostedModels))!
    precondition(!offline.reachable && offline.models == two.models && offline.tps == two.tps)
    precondition(offline.stateText(at: Date()) == "offline")
    precondition(SparkDrawing.hoverDetails(offline) == ["No answer from the Spark"])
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

// Pixel row of a point offset below the top of the Spark row.
private func top(_ image: NSBitmapImageRep, row: Int) -> Int {
    let scale = image.pixelsWide / Int(image.size.width)
    return image.pixelsHigh - (12 + Int(HoverCardPanel.rowHeight)) * scale + row * scale
}

// Count separate marks in the Spark row, ignoring the plate between them.
@MainActor
private func hoverMarks(_ image: NSBitmapImageRep, from left: Int, rows: Range<Int>) -> [Range<Int>] {
    let scale = image.pixelsWide / Int(image.size.width)
    let top = image.pixelsHigh - (12 + Int(HoverCardPanel.rowHeight)) * scale
    let lines = (top + rows.lowerBound * scale)..<(top + rows.upperBound * scale)
    let background = image.colorAt(x: 10 * scale, y: lines.lowerBound)
    return (left * scale..<(image.pixelsWide - 12 * scale)).split { x in
        lines.allSatisfy { image.colorAt(x: x, y: $0) == background }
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
        (.normal, "normal", 910, 138), (.compact, "compact", 355, 54), (.pinched, "pinched", 92, 12)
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

        let hover = HoverCardPanel()
        let hoverReadings = [readings[3]]
        let size = hover.size(for: hoverReadings, spark: busy, at: now)
        precondition(size.height > hover.size(for: hoverReadings, at: now).height, "Spark needs its own hover row")
        let rows = HoverCardRowsView(frame: NSRect(origin: .zero, size: size))
        rows.theme = .ticks
        rows.now = now
        rows.readings = hoverReadings
        rows.spark = busy
        try write(render(rows, dark: dark), name: "hover-\(scheme)", to: directory)
        rows.spark = eight
        let wide = render(rows, dark: dark)
        let bar = hoverMarks(wide, from: 12, rows: 21..<22)
        let tick = hoverMarks(wide, from: 12, rows: 25..<26)
        check(bar.count == 5 && tick == [bar[1]]
              && bar[1].lowerBound - bar[0].upperBound == bar[2].lowerBound - bar[1].upperBound,
              "Eight lanes draw four segments with the two-lane tick centered in the first gap (\(scheme))")
        let segments = [bar[0], bar[2], bar[3], bar[4]]
        let fills = segments.map { wide.colorAt(x: ($0.lowerBound + $0.upperBound) / 2, y: top(wide, row: 21)) }
        check(fills[0] == fills[1] && fills[2] == fills[3] && fills[0] != fills[2],
              "Four busy of eight lanes light two of four segments (\(scheme))")
        try write(wide, name: "hover-eight-\(scheme)", to: directory)

        let scale = wide.pixelsWide / Int(wide.size.width)
        let leftEdge = 12 * scale
        let rightEdge = wide.pixelsWide - 12 * scale
        rows.spark = sparkStatus(reachable: true, tps: 15.8, running: 4, lanesTotal: 8, lanesOurs: 0)
        let noShare = hoverMarks(render(rows, dark: dark), from: 12, rows: 25..<26)
        check(noShare.count == 1 && noShare[0].lowerBound == leftEdge && noShare[0].count == 2 * scale,
              "A share of zero keeps the tick inside the left edge (\(scheme))")
        rows.spark = sparkStatus(reachable: true, tps: 15.8, running: 4, lanesTotal: 8, lanesOurs: 8)
        let fullShare = hoverMarks(render(rows, dark: dark), from: 12, rows: 25..<26)
        check(fullShare.count == 1 && fullShare[0].upperBound == rightEdge && fullShare[0].count == 2 * scale,
              "A full share keeps the tick inside the right edge (\(scheme))")
        rows.spark = offline
        let unavailable = render(rows, dark: dark)
        let dashes = hoverMarks(unavailable, from: Int(size.width) - 84, rows: 1..<15)
        check(dashes.count == 2 && dashes[0].count == dashes[1].count, "Offline hover speed shows -- (\(scheme))")
        try write(unavailable, name: "hover-offline-\(scheme)", to: directory)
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
        if failures > 0 { exit(1) }
        print("Spark cell checks passed")
    }
}
