import AppKit

extension BubblePanel {
    fileprivate var usageOverlay: HoverCardPanel { hoverCard }
    fileprivate func speedSamples(at now: Date) -> [SparkSample] { sparkHistory.samples(at: now) }
    fileprivate func windowedSpeedSamples(at now: Date) -> [SparkSample] { sparkSamples(at: now) }
    fileprivate func storedSpeedSamples(at now: Date) -> [SparkSample] {
        sparkHistory.samples(at: now, window: 24 * 3600)
    }
    fileprivate func openHoverCard() { showHoverCard() }
    fileprivate func pointerLeftHoverCard() { hoverCardChanged(false) }
}

extension SystemStatsView {
    fileprivate var statsOverlay: StatsHoverPanel { hoverPanel }
    fileprivate var lastSampleTime: Date? { reading?.sampledAt }
    fileprivate var historySampleCount: Int { history.samples(at: reading?.sampledAt ?? Date()).count }
    fileprivate var pendingHover: Bool { hoverTimer != nil }
    fileprivate var topAppsRefresh: Timer? { topAppsTimer }
    fileprivate var canShowHover: Bool { availableForEffects }
}

extension NSPasteboard {
    @objc fileprivate class func docksideCheckPasteboard() -> NSPasteboard { isolatedPasteboard }
}

private let isolatedPasteboard = NSPasteboard.withUniqueName()

@main
@MainActor
private enum OverlaySettingsCheck {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        delegate.installMainMenu()
        Task {
            do {
                try verifyUsage()
                try verifySparkClockAndPartialRedraw()
                verifyUsageDrawing()
                try verifyHistory()
                verifyOverlayLayout()
                verifyTimelineStems()
                try verifyFeedSeriesCharts()
                try verifySparkPillCell()
                verifyBubbleFiveHour()
                try verifyIconlessPills()
                verifyPaceAndProjection()
                verifySparkOverlay()
                try verifySplitLanes()
                try await verifySplitZoom()
                try await verifyFixedViewportZoom()
                try await verifyV073Repairs()
                try verifyRound2()
                verifyLightTextContrast()
                try await verifySettings()
                print("PASS Dockside v0.7 production overlays, settings actions, persisted defaults and Halfwin host layout")
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
        app.run()
    }

    private static var dock: DockLocation {
        DockLocation(frame: NSRect(x: 720, y: 5, width: 480, height: 50), orientation: .bottom,
                     screenFrame: NSRect(x: 0, y: 0, width: 1920, height: 1080), backingScale: 2)
    }

    private static func spark(speed: Int, at timestamp: Date) throws -> SparkStatus {
        let time = UsageDate.format(timestamp)
        let json = """
        {"reachable":true,"models":["Sample Model"],"tps":\(speed),
         "tps_at":"\(time)","checked_at":"\(time)","running":2,"waiting":1,"lanes_total":6,"lanes_ours":3}
        """
        return try JSONDecoder().decode(SparkStatus.self, from: Data(json.utf8))
    }

    private static func usage(at now: Date, telemetry: AccountTelemetry? = nil) -> [UsageReading] {
        let seats: [(String, UsageReading.Provider)] = [
            ("Claude", .claude), ("Team", .feed(colorHex: "#3EAD84")),
            ("Studio", .feed(colorHex: "#5297CF")), ("Codex", .codex), ("Gemini", .gemini)
        ]
        return seats.enumerated().flatMap { index, seat -> [UsageReading] in
            let (name, provider) = seat
            let resets = provider == .codex
                ? [BankedReset(kind: "full", title: "Full reset", expiresAt: now + 86400)] : nil
            let anthropic = index < 3
            // Five resets spread across the week, as the approved timeline mockup shows them.
            let date = now + [1.6, 2.0, 2.9, 3.5, 4.6][index] * 86400
            let week = UsageReading(label: name, provider: provider, duration: 7 * 86400,
                                    used: index == 0 ? 76 : Double(22 + index * 9),
                                    resetsAt: date, observedAt: now, stateIsOK: true, account: name,
                                    isWeekly: true, bankedResets: resets, isAnthropicFeedAccount: anthropic,
                                    telemetry: index == 0 ? telemetry : nil)
            var readings = [week]
            if index < 4 {
                readings.append(UsageReading(label: name + " 5h", provider: provider, duration: 5 * 3600,
                                             used: 37, resetsAt: now + 2 * 3600, observedAt: now,
                                             stateIsOK: true, account: name, isAnthropicFeedAccount: anthropic,
                                             telemetry: index == 0 ? telemetry : nil))
            }
            if anthropic {
                readings.append(UsageReading(label: name + " Fable", provider: provider, duration: 7 * 86400,
                                             used: 18, resetsAt: date, observedAt: now, stateIsOK: true,
                                             hoverOnly: true, account: name, isAnthropicFeedAccount: true,
                                             telemetry: index == 0 ? telemetry : nil))
            }
            return readings
        }
    }

    /// A week of saved points per weekly and Fable reading: a monotonic cumulative curve with daily steps, so
    /// the trajectory charts draw real, non-linear usage lines and no point ever looks like a window reset.
    private static func seedHistory(_ history: UsageHistory, _ readings: [UsageReading], at now: Date) {
        for reading in readings where reading.isCurrent(at: now) && !reading.isFiveHour {
            guard let used = reading.used, let reset = reading.resetsAt, let duration = reading.duration else { continue }
            let account = reading.account ?? reading.label
            let start = reset.addingTimeInterval(-duration)
            let steps = 60
            for step in 0..<steps {
                let fraction = Double(step) / Double(steps)
                let curve = 0.55 * pow(fraction, 2.2) + 0.45 * (floor(fraction * 7) / 7 + fraction / 7 * 0.5)
                let value = min(used, used * curve)
                let at = start.addingTimeInterval((now.timeIntervalSince(start) - 3600) * fraction)
                history.record(account: account, fable: reading.hoverOnly, used: value, resetsAt: reset, duration: duration,
                               source: UsageHistory.sourceID(nil), at: at)
            }
        }
    }

    private static func verifyUsage() throws {
        let now = Date()
        let readings = usage(at: now)
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        seedHistory(panel.usageHistory, readings, at: now)
        panel.update(readings)
        for (index, offset) in [-45.0, -30, -15, -1].enumerated() {
            panel.updateSpark(try spark(speed: 12 + index * 2, at: now + offset))
        }
        let bubble = panel.contentView!
        let overlay = panel.usageOverlay
        let card = overlay.card
        card.now = now
        panel.place(leftOf: dock)
        let beside = panel.frame
        precondition(beside.width == 610 && beside.height == dock.frame.height,
                     "Six Option A cells are 610 points wide at a 50-point Dock: \(beside.width)")
        panel.setAlignment(.centered)
        precondition(panel.frame.minX < beside.minX && panel.frame.size == beside.size)
        panel.setAlignment(.beside)
        precondition(panel.frame == beside)
        let size = overlay.size(maxWidth: dock.screenFrame.width, maxHeight: 700)
        precondition(size.width >= 600 && size.height < 700)
        let words = card.accessibilityValue() as? String ?? ""
        precondition(words.contains("Weekly reset timeline") && words.contains("ahead") && words.contains("under"))
        precondition(size.width == 644, "Three columns of 200-point tiles make the overlay 644 points wide: \(size.width)")
        let labels = card.timelineLabels(from: now)
        let daySeven = (now + 7 * 86400).formatted(.dateTime.weekday(.abbreviated))
        precondition(labels.count == 8 && labels.first == "now" && labels.last == daySeven
                     && !labels.contains { $0.contains("+") }, "Timeline labels must be real weekdays: \(labels)")
        precondition(words.components(separatedBy: "Fable 18%").count == 4)
        precondition(words.contains("Full reset · expires") && words.contains("Sample Model") && words.contains("Resets "))
        precondition(words.contains("last 15 minutes"), words)
        let bubbleWords = bubble.accessibilityValue() as? String ?? ""
        precondition(bubbleWords.contains("5h") && bubbleWords.contains("1 banked reset") && !bubbleWords.contains("Fable"))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            card.appearance = panel.appearance
            for theme in DocksideTheme.allCases {
                panel.setTheme(theme)
                bubble.layoutSubtreeIfNeeded()
                let bubbleImage = render(bubble)
                let aiImage = render(card)
                let mode = appearance == .aqua ? "light" : "dark"
                // Glass backdrops have no desktop to blur off screen, so the saved bubble is the meters on the plate.
                let meters = descendants(bubble).first { $0 is UsageMetersView } ?? bubble
                try save(render(meters), name: "bubble-\(theme.rawValue)-\(mode)")
                if theme == .ticks { try save(aiImage, name: "usage-overlay-" + mode) }
                let palette = DocksidePalette(dark: appearance == .darkAqua)
                precondition(hasColor(palette.provider(.claude), in: bubbleImage), "Claude weekly bar, \(theme)")
                precondition(hasColor(.white, in: bubbleImage, tolerance: 0.015), "White pace tick, \(theme)")
                precondition(hasColor(palette.fable, in: aiImage), "Dedicated Fable bar, \(theme)")
                precondition(hasColor(palette.spark, in: aiImage), "Spark lane or chart, \(theme)")
                precondition(hasColor(palette.legible(palette.spark), in: aiImage), "Spark speed text, \(theme)")
                precondition(hasColor(palette.provider(.codex), in: aiImage), "Codex projection, \(theme)")
            }
        }
    }

    /// Feed series -> history merge -> trajectory chart: a full-week series draws a real, bowed solid curve; a series
    /// that starts mid-week draws a faint dashed lead-in and a solid measured curve; no series never draws a solid
    /// ruler-straight line.
    private static func verifyFeedSeriesCharts() throws {
        let now = Date()
        let pad = UsageOverlayView.padding
        let chartLeft = pad + 10, chartWidth = 476 - 2 * pad - 20
        func chartX(_ fraction: Double) -> CGFloat { chartLeft + CGFloat(fraction) * chartWidth }
        let header = UsageOverlayView.headerHeight(width: 476)
        func chartY(_ share: Double) -> CGFloat { header + 9 + 36 + 5 + 60 - CGFloat(share) * 60 }
        func box(_ fraction: Double, _ share: Double) -> NSRect {
            NSRect(x: chartX(fraction) - 2.5, y: chartY(share) - 2.5, width: 5, height: 5)
        }
        let week: TimeInterval = 7 * 86400
        let reset = now + 3.5 * 86400
        let start = reset - week
        func feedWeek(_ points: [UsageSamplePoint]?) -> UsageReading {
            UsageReading(label: "Sample", provider: .codex, duration: week, used: 60, resetsAt: reset, observedAt: now,
                         stateIsOK: true, account: "Sample", isWeekly: true, series: points).markedFromFeed()
        }
        // Convex: 60% at the current half-week, but only 7.5% by a quarter of the week.
        func points(from: Double, to: Double) -> [UsageSamplePoint] {
            stride(from: from, through: to, by: 0.01).map { fraction in
                UsageSamplePoint(at: start + week * fraction, used: 60 * pow(fraction / 0.5, 3))
            }
        }
        let url = "https://feed.example/usage"
        func rendered(_ series: [UsageSamplePoint]?, dark: Bool) -> (NSBitmapImageRep, UsageHistory, NSColor) {
            let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
            defer { panel.stop() }
            let card = panel.usageOverlay.card
            card.now = now
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.update([feedWeek(series)], feed: url)
            card.frame.size = card.fit(maxWidth: 476)
            return (render(card), panel.usageHistory, card.docksidePalette.provider(.codex))
        }
        for dark in [false, true] {
            // Full week of points: the curve bows well under the even-pace line.
            let (full, history, color) = rendered(points(from: 0, to: 0.49), dark: dark)
            let merged = history.series[UsageHistory.key("Sample", fable: false)]?.points ?? []
            precondition(merged.count >= 40 && zip(merged, merged.dropFirst()).allSatisfy { $0.at < $1.at },
                         "The feed series must merge into saved history in order: \(merged.count)")
            precondition(hasColor(color, in: full, region: box(0.25, 0.075), tolerance: 0.05),
                         "A full-week series must draw its real curve at 25% of the week (dark=\(dark))")
            precondition(!hasColor(color, in: full, region: box(0.25, 0.30), tolerance: 0.05),
                         "A full-week series must not draw a straight solid line (dark=\(dark))")
            // Tracking began mid-week: dashed lead-in, solid measured curve.
            let (mid, _, _) = rendered(points(from: 0.30, to: 0.49), dark: dark)
            precondition(hasColor(color, in: mid, region: box(0.40, 60 * pow(0.4 / 0.5, 3) / 100), tolerance: 0.05),
                         "A mid-week series must draw its measured curve solid (dark=\(dark))")
            let leadMid = 60 * pow(0.3 / 0.5, 3) / 100 / 2
            precondition(!hasColor(color, in: mid, region: box(0.15, leadMid), tolerance: 0.05),
                         "A mid-week series must lead in with a faint dashed line, not a solid one (dark=\(dark))")
            let (bare, _, _) = rendered(nil, dark: dark)
            let ink = regionPixels(mid, box(0.15, leadMid)) != regionPixels(bare, box(0.15, leadMid))
            precondition(ink, "The dashed lead-in must be visible (dark=\(dark))")
            // No series at all: never a solid ruler-straight line from the origin.
            precondition(!hasColor(color, in: bare, region: box(0.25, 0.30), tolerance: 0.05),
                         "With no measured points the chart must not draw a solid straight line (dark=\(dark))")

            let first = UsageSamplePoint(at: start, used: 16)
            let quarter = UsageSamplePoint(at: start + week * 0.25, used: 25)
            let nearNow = UsageSamplePoint(at: now - 300, used: 47)
            let (edges, edgeHistory, _) = rendered([first, quarter, nearNow], dark: dark)
            let (withoutEdges, _, _) = rendered([quarter], dark: dark)
            precondition(edgeHistory.series[UsageHistory.key("Sample", fable: false)]?.points.contains {
                $0.at == nearNow.at.timeIntervalSinceReferenceDate && $0.used == nearNow.used
            } == true, "The observation from five minutes ago must be saved")
            precondition(hasColor(color, in: edges, region: box(0.06, 0.1816), tolerance: 0.05)
                         && !hasColor(color, in: withoutEdges, region: box(0.06, 0.1816), tolerance: 0.05),
                         "The measurement at the exact start must draw a solid curve from its measured value")
            precondition(hasColor(color, in: edges, region: box(0.5, 0.49), tolerance: 0.05)
                         && !hasColor(color, in: withoutEdges, region: box(0.5, 0.49), tolerance: 0.05),
                         "The measurement five minutes before now must change the plotted tail")
        }
        print("PASS trajectory renders the exact week start and a five-minute-old measurement in light and dark")

        // History merging keeps measurements between feed points and resolves close pairs by recency.
        let source = UsageHistory.sourceID(url)
        let history = UsageHistory(file: nil)
        let mergeNow = start + 4 * 86400
        let local = mergeNow - 600
        history.record(account: "M", used: 51, resetsAt: reset, duration: week, source: source, at: local)
        let feed = (1...50).map { UsageSamplePoint(at: start + Double($0) * 3600 * 1.5, used: Double($0) * 0.5) }
            + [UsageSamplePoint(at: start + 75 * 3600 + 20, used: 99), UsageSamplePoint(at: start - 3600, used: 1),
               UsageSamplePoint(at: mergeNow + 3600, used: 80)]
        history.mergeSeries(account: "M", points: feed, resetsAt: reset, duration: week, source: source, at: mergeNow)
        let key = UsageHistory.key("M", fable: false)
        let result = history.series[key]?.points ?? []
        precondition(result.count == 51 && zip(result, result.dropFirst()).allSatisfy { $0.at + UsageHistory.mergeSpacing <= $1.at },
                     "Merged series must be strictly ordered, deduped and inside the window: \(result.count)")
        precondition(result.last?.used == 51 && result.first?.used == 0.5, "Newer local points must survive the merge")
        precondition(result.dropLast().last?.used == 99, "The later of two feed observations must win")
        let partialKey = UsageHistory.key("Partial", fable: false)
        let recent = start + 3600
        history.record(account: "Partial", used: 30, resetsAt: reset, duration: week, source: source, at: recent - 600)
        history.mergeSeries(account: "Partial", points: [UsageSamplePoint(at: recent, used: 40)], resetsAt: reset,
                            duration: week, source: source, at: recent)
        history.record(account: "Partial", used: 43, resetsAt: reset, duration: week, source: source, at: recent + 30)
        let partial = [UsageSamplePoint(at: start, used: 5), UsageSamplePoint(at: recent, used: 40),
                       UsageSamplePoint(at: recent + 30, used: 40)]
        history.mergeSeries(account: "Partial", points: partial, resetsAt: reset, duration: week, source: source,
                            at: recent + 60)
        precondition(history.series[partialKey]?.points.map(\.used) == [5, 30, 43],
                     "A partial feed must keep the saved midpoint and prefer the newer live burst, including an exact tie")
        history.record(account: "Partial", used: 44, resetsAt: reset, duration: week, source: source, at: recent + 30)
        precondition(history.series[partialKey]?.points.map(\.used) == [5, 30, 44],
                     "A live record replaces a previously saved point at the same time")
        print("PASS partial feed preserves the midpoint and the newest burst, including timestamp ties")
        let bigFeed = (0..<500).map { UsageSamplePoint(at: start + Double($0) * 600, used: Double($0) / 10) }
        history.mergeSeries(account: "M", points: bigFeed, resetsAt: reset, duration: week, source: source, at: mergeNow + 0)
        let thinned = history.series[key]?.points ?? []
        precondition(thinned.count <= UsageHistory.capacity && thinned.first?.at == start.timeIntervalSinceReferenceDate
                     && thinned.count > 100, "A long series must thin evenly and keep the window start: \(thinned.count)")
        history.mergeSeries(account: "M", points: feed, resetsAt: reset + 86400, duration: week, source: source, at: mergeNow)
        precondition((history.series[key]?.points.count ?? 0) < 60 && history.series[key]?.resetsAt
                     == (reset + 86400).timeIntervalSinceReferenceDate, "A new window must start a fresh series")
    }

    /// Option A Spark cell: bolt and speed on top, lanes in the weekly bar row, state text and "tok/s" below;
    /// an offline Spark keeps an older Ladder's plotted figure, and with none says "offline" alone with no "tok/s".
    private static func verifySparkPillCell() throws {
        let now = Date()
        let time = UsageDate.format(now)
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        panel.update([])
        func cell(_ json: String, dark: Bool) -> NSBitmapImageRep {
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.updateSpark(status(json), at: now)
            panel.place(leftOf: dock)
            panel.contentView!.layoutSubtreeIfNeeded()
            let meters = descendants(panel.contentView!).compactMap { $0 as? UsageMetersView }.first!
            meters.now = now
            return render(meters)
        }
        let busy = """
            {"reachable":true,"models":["Sample Model"],"tps":41.8,"tps_at":"\(time)","checked_at":"\(time)",
             "running":3,"waiting":0,"lanes_total":6,"lanes_ours":3}
            """
        let offline = """
            {"reachable":false,"models":["Sample Model"],"running":0,"waiting":0,"lanes_total":6,"checked_at":"\(time)"}
            """
        let left = NSRect(x: 10, y: 36, width: 50, height: 12)
        let unit = NSRect(x: 70, y: 36, width: 30, height: 12)
        let speed = NSRect(x: 50, y: 3, width: 50, height: 17)
        let lanes = NSRect(x: 10, y: 23, width: 90, height: 8)
        for dark in [false, true] {
            // Both passes reuse one reading time, so each starts from an empty series.
            panel.updateSpark(nil)
            let live = cell(busy, dark: dark)
            let kept = cell(offline, dark: dark)
            precondition(inkBounds(kept, speed) != nil && inkBounds(kept, unit) != nil,
                         "An offline Spark keeps the plotted figure with its unit, as the hover card does (dark=\(dark))")
            panel.updateSpark(nil)
            let down = cell(offline, dark: dark)
            precondition(inkBounds(live, left) != nil && inkBounds(live, unit) != nil,
                         "A live Spark shows its state text and tok/s (dark=\(dark))")
            precondition(inkBounds(down, left) != nil && inkBounds(down, unit) == nil,
                         "An offline Spark shows \"offline\" alone (dark=\(dark))")
            precondition(inkBounds(live, speed) != nil, "The speed sits top right (dark=\(dark))")
            precondition(inkBounds(live, lanes).map { $0.maxX - $0.minX >= 35 } == true,
                         "The lit lanes start at the cell edge (dark=\(dark)): \(String(describing: inkBounds(live, lanes)))")
            precondition(hasColor(DocksidePalette(dark: dark).spark, in: live, region: lanes), "Busy lanes use NVIDIA green")
        }
    }

    private static func verifySparkClockAndPartialRedraw() throws {
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let now = Date()
        let card = panel.usageOverlay.card
        for (index, age) in [45.0, 30, 15, 0].enumerated() {
            let received = now - age
            let status = try spark(speed: 12 + index, at: received + 0.050)
            card.now = received
            panel.updateSpark(status, at: received)
            let spoken = card.accessibilityValue() as? String ?? ""
            precondition(spoken.contains("tokens per second live"), spoken)
        }
        let samples = panel.speedSamples(at: now)
        precondition(samples.compactMap { $0.value?.decode } == [12, 13, 14, 15]
                     && samples.map(\.at) == [now - 45, now - 30, now - 15, now],
                     "Future feed samples must be recorded at receipt")
        panel.updateSpark(try spark(speed: 15, at: now + 0.050), at: now + 1)
        precondition(panel.speedSamples(at: now + 1).count == 4, "A cached Spark reading must not repeat")

        card.frame.size = card.fit(maxWidth: 330)
        let header = UsageOverlayView.headerHeight(width: card.bounds.width)
        let dirty = NSRect(x: 0, y: 0, width: card.bounds.width, height: header)
        let statusBand = NSRect(x: 24, y: header + 154, width: 440, height: 18)
        let emptyBand = NSRect(x: 14, y: header + 8, width: 300, height: 18)
        let fullSpark = render(card, background: false)
        precondition(regionPixels(fullSpark, statusBand).contains { $0 != 0 }, "Spark card must paint on a full redraw")
        let partialSpark = render(card, background: false, draw: { card.draw(dirty) })
        precondition(regionPixels(partialSpark, statusBand).allSatisfy { $0 == 0 },
                     "A partial redraw outside the Spark card must leave the status band alone")
        panel.updateSpark(nil)
        card.frame.size = card.fit(maxWidth: 330)
        let empty = render(card, background: false, draw: { card.draw(NSRect(x: 0, y: 0, width: card.bounds.width, height: header)) })
        precondition(regionPixels(empty, emptyBand).contains { $0 != 0 }, "The empty state must still paint its message")
    }

    private static func verifyUsageDrawing() {
        let now = Date()
        let red = UsageReading.Provider.feed(colorHex: "#FF0000")
        func reading(_ hours: Double, used: Double, remaining: Double, resets: [BankedReset]? = nil) -> UsageReading {
            UsageReading(label: hours == 5 ? "Sample 5h" : "Sample", provider: red, duration: hours * 3600,
                         used: used, resetsAt: now + remaining * 3600, observedAt: now,
                         stateIsOK: true, account: "Sample", isWeekly: hours > 5, bankedResets: resets)
        }
        let week = reading(168, used: 19, remaining: 84)
        let fiveHour = reading(5, used: 62, remaining: 3)
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let card = panel.usageOverlay.card
        card.now = now
        panel.update([week, fiveHour])
        card.frame.size = card.fit(maxWidth: 1000)
        precondition(card.bounds.width == 644, "A one-row overview is as wide as the zoom: \(card.bounds.width)")
        let spoken = card.accessibilityValue() as? String ?? ""
        precondition(spoken.contains("31% under") && !spoken.contains("-31% under"), spoken)

        for dark in [false, true] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let palette = card.docksidePalette
            let image = render(card)
            let colors = [palette.provider(red), palette.fiveHour(red)]
            precondition(colors.allSatisfy { hasColor($0, in: image) && !isRed($0) },
                         "The red feed must render two colors outside the red hue range")
            if let pixel = firstRedPixel(image) {
                preconditionFailure("Red feed color leaked into the AI Usage overlay (dark=\(dark)): \(pixel)")
            }
        }

        // Pale and desaturated reds must leave the red hue range too, in the overlay and the bubble.
        for hex in ["#FFB6B6", "#B08080", "#FF5A5A", "#8C1E1E", "#FF005C", "#FF007B", "#FF4500"] {
            let pale = UsageReading.Provider.feed(colorHex: hex)
            let readings = [UsageReading(label: "Pale", provider: pale, duration: 168 * 3600, used: 40,
                                         resetsAt: now + 84 * 3600, observedAt: now, stateIsOK: true,
                                         account: "Pale", isWeekly: true),
                            UsageReading(label: "Pale 5h", provider: pale, duration: 5 * 3600, used: 62,
                                         resetsAt: now + 3 * 3600, observedAt: now, stateIsOK: true, account: "Pale")]
            panel.update(readings)
            card.frame.size = card.fit(maxWidth: 1000)
            for dark in [false, true] {
                card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let palette = card.docksidePalette
                precondition(!isRed(palette.provider(pale)) && !isRed(palette.fiveHour(pale)),
                             "\(hex) must map outside the red hue range (dark=\(dark))")
                if let pixel = firstRedPixel(render(card)) {
                    preconditionFailure("\(hex) leaked red into the AI Usage overlay (dark=\(dark)): \(pixel)")
                }
            }
        }

        let reset = BankedReset(kind: "full", title: "Full reset", expiresAt: now + 86400)
        panel.update([reading(5, used: 62, remaining: 3, resets: [reset])])
        card.frame.size = card.fit(maxWidth: 1000)
        let bankedNote = NSRect(x: 14, y: 36, width: 448, height: 100)
        let banked = regionPixels(render(card), bankedNote)
        precondition((card.accessibilityValue() as? String)?.contains(reset.expiryLine) == true)
        panel.update([fiveHour])
        card.frame.size = card.fit(maxWidth: 1000)
        precondition(banked != regionPixels(render(card), bankedNote), "A five-hour-only account must draw its banked count")

        let bubble = panel.contentView!
        let full = UsageReading(label: "Sample", provider: red, duration: nil, used: 100,
                                resetsAt: now + 86400, observedAt: now, stateIsOK: true, isWeekly: true)
        panel.update([full])
        panel.place(leftOf: dock)
        for theme in [DocksideTheme.ticks, .pixel] {
            panel.setTheme(theme)
            let scale = 12
            let image = render(bubble, scale: scale)
            let color = bubble.docksidePalette.provider(red)
            let y = Int(27 * CGFloat(scale))
            var widths: [Int] = []
            var width = 0
            for x in 0..<image.pixelsWide {
                if let pixel = image.colorAt(x: x, y: y), matches(color, pixel, tolerance: 0.12) {
                    width += 1
                } else if width > 0 {
                    widths.append(width)
                    width = 0
                }
            }
            precondition(widths.count == 10 && widths.max()! - widths.min()! <= 3,
                         "\(theme) must draw ten matching segments: \(widths)")
            let corner = image.colorAt(x: Int(14.0 * CGFloat(scale)), y: Int(24.0 * CGFloat(scale)))
            precondition((theme == .ticks) == (corner.map { matches(color, $0, tolerance: 0.12) } ?? false)
                         || theme == .pixel, "Rounded ticks must be soft rectangles, never round bubbles")
        }
    }

    // MARK: v0.7.1 regressions

    private static func reading(_ label: String, _ provider: UsageReading.Provider, hours: Double, used: Double,
                                remaining: Double, account: String = "Sample", weekly: Bool = false,
                                fable: Bool = false, now: Date) -> UsageReading {
        UsageReading(label: label, provider: provider, duration: hours * 3600, used: used,
                     resetsAt: now + remaining * 3600, observedAt: now, stateIsOK: true, hoverOnly: fable,
                     account: account, isWeekly: weekly)
    }

    private static func status(_ json: String) -> SparkStatus {
        try! JSONDecoder().decode(SparkStatus.self, from: Data(json.utf8))
    }

    private static func verifyHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dockside-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("usage-history.json")
        let feed = "https://feed.example/usage?token=secret"
        let source = UsageHistory.sourceID(feed)
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let week: TimeInterval = 7 * 86400
        let reset = start + week

        // Sampling: a flat account keeps a 20-minute heartbeat; a slow climb keeps a point per half point once
        // five minutes passed; a quick burst of 2 points or more is kept at once so slopes stay real.
        let history = UsageHistory(file: file)
        for index in 0...480 {
            history.record(account: "A", used: 5, resetsAt: reset, duration: week, source: source,
                           at: start + Double(index) * 15)
        }
        let kept = history.series[UsageHistory.key("A", fable: false)]?.points ?? []
        precondition(kept.map(\.at) == (0...6).map { start.timeIntervalSinceReferenceDate + Double($0) * 1200 },
                     "A flat account must keep one point per 20 minutes: \(kept.map(\.at))")
        for index in 0...480 {
            history.record(account: "Slow", used: Double(index) / 50, resetsAt: reset, duration: week, source: source,
                           at: start + Double(index) * 15)
        }
        let slow = history.series[UsageHistory.key("Slow", fable: false)]?.points ?? []
        precondition(slow.count == 20 && zip(slow, slow.dropFirst()).allSatisfy { $1.at - $0.at == 375 && $1.used - $0.used >= 0.5 },
                     "A slow climb must keep a point per half point after five minutes: \(slow.map(\.used))")
        history.record(account: "Burst", used: 1, resetsAt: reset, duration: week, source: source, at: start)
        history.record(account: "Burst", used: 1.4, resetsAt: reset, duration: week, source: source, at: start + 15)
        history.record(account: "Burst", used: 3.6, resetsAt: reset, duration: week, source: source, at: start + 30)
        precondition(history.series[UsageHistory.key("Burst", fable: false)]?.points.map(\.used) == [1, 3.6],
                     "A 2 point jump must be kept at once and a 0.4 point drift must not")
        precondition(!history.savePending)
        let reloaded = UsageHistory(file: file)
        precondition(reloaded.series[UsageHistory.key("A", fable: false)]?.points == kept, "Completed intervals must persist")
        let saved = try String(contentsOf: file, encoding: .utf8)
        precondition(!saved.contains("feed.example") && !saved.contains("secret"), "The feed URL must never be saved")
        precondition(history.points(account: "A", resetsAt: reset, duration: week, source: source).count == kept.count)
        precondition(history.points(account: "A", resetsAt: reset, duration: week, source: UsageHistory.sourceID("https://other.example")).isEmpty,
                     "Another feed must not read this feed's points")

        // A reset that advances 15 minutes and drops use starts a fresh window.
        let later = start + 7200 + 15
        history.record(account: "A", used: 3, resetsAt: reset + 900, duration: week, source: source, at: later)
        precondition(history.series[UsageHistory.key("A", fable: false)]?.points.map(\.used) == [3],
                     "A reset advancing 15 minutes must drop the old window: \(history.series[UsageHistory.key("A", fable: false)]?.points ?? [])")
        // Small reset-time jitter keeps the window.
        history.record(account: "A", used: 40, resetsAt: reset + 900 + 20, duration: week, source: source, at: later + 3600)
        precondition(history.series[UsageHistory.key("A", fable: false)]?.points.count == 2, "Reset jitter must not start a new window")
        // A significant drop with the same reset time starts a fresh window.
        history.record(account: "A", used: 0, resetsAt: reset + 900 + 20, duration: week, source: source, at: later + 7200)
        precondition(history.series[UsageHistory.key("A", fable: false)]?.points.map(\.used) == [0], "A drop in use must start a new window")
        // A different feed for the same account key starts a fresh window.
        history.record(account: "A", used: 1, resetsAt: reset + 920, duration: week, source: UsageHistory.sourceID("https://other.example"),
                       at: later + 7300)
        precondition(history.series[UsageHistory.key("A", fable: false)]?.points.map(\.used) == [1], "A changed feed must isolate old points")
        history.prune(now: reset + 2000)
        precondition(history.series[UsageHistory.key("A", fable: false)] == nil, "An expired window must be pruned")

        // A spike is kept at once and a later fall still rolls the saved history over after a restart.
        let spike = start + 3000 + 15
        for (time, used) in [(start, 1.0), (spike - 15, 2), (spike, 90)] {
            history.record(account: "Restart", used: used, resetsAt: reset, duration: week, source: source, at: time)
        }
        let restartKey = UsageHistory.key("Restart", fable: false)
        let restarted = UsageHistory(file: file)
        precondition(restarted.series[restartKey]?.points.map(\.used) == [1, 2, 90], "The spike must be kept")
        let resetTime = spike + 120
        restarted.record(account: "Restart", used: 3, resetsAt: reset, duration: week, source: source, at: resetTime)
        let afterRestart = UsageHistory(file: file)
        precondition(afterRestart.series[restartKey]?.points.map(\.used) == [3]
                     && afterRestart.series[restartKey]?.resetAfter == resetTime.timeIntervalSinceReferenceDate,
                     "A drop from a spike must roll over the saved history after restart")
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        restarted.record(account: "Restart", used: 3, resetsAt: reset, duration: week, source: source, at: resetTime + 15)
        let after = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        precondition(before != nil && before == after, "An unchanged reading between samples must not replace the file")
        afterRestart.record(account: "Restart", used: 90, resetsAt: reset, duration: week, source: source, at: spike)
        let stale = [UsageSamplePoint(at: spike, used: 90), UsageSamplePoint(at: resetTime, used: 3),
                     UsageSamplePoint(at: resetTime + 120, used: 4)]
        afterRestart.mergeSeries(account: "Restart", points: stale, resetsAt: reset, duration: week, source: source,
                                 at: resetTime + 120)
        precondition(afterRestart.series[restartKey]?.points.map(\.used) == [3, 4],
                     "A stale feed or recording must never restore pre-reset usage")
        afterRestart.mergeSeries(account: "Restart", points: stale, resetsAt: reset + 900, duration: week,
                                 source: source, at: resetTime + 120)
        precondition(afterRestart.series[restartKey]?.resetAfter == nil
                     && afterRestart.series[restartKey]?.points.first?.used == 90,
                     "A scheduled window rollover clears the reset boundary")
        print("PASS 90% to 3% reset survives restart and rejects stale readings before the boundary")

        // Weekly and Fable points of one account share the 240-point cap.
        let long = 40 * 86400.0
        let capped = UsageHistory(file: file)
        for index in 0..<150 {
            for fable in [false, true] {
                capped.record(account: "B", fable: fable, used: 10, resetsAt: start + long, duration: long, source: source,
                              at: start + Double(index) * UsageHistory.heartbeat)
            }
        }
        func combined(_ history: UsageHistory) -> Int {
            (history.series[UsageHistory.key("B", fable: false)]?.points.count ?? 0)
                + (history.series[UsageHistory.key("B", fable: true)]?.points.count ?? 0)
        }
        precondition(combined(capped) == UsageHistory.capacity, "Weekly plus Fable must cap at 240: \(combined(capped))")
        precondition(combined(UsageHistory(file: file)) == UsageHistory.capacity, "The saved file must respect the cap")

        // A long weekly feed shares space with an older Fable feed. A poll between
        // heartbeats must leave the in-memory history and the on-disk file alone.
        let sharedFile = folder.appendingPathComponent("shared-history.json")
        let shared = UsageHistory(file: sharedFile)
        let fable = (0..<80).map { UsageSamplePoint(at: start + Double($0) * 600, used: 8) }
        let weekly = (100..<400).map { UsageSamplePoint(at: start + Double($0) * 600, used: 30) }
        let pollTime = weekly.last!.at + 300
        func pollShared(at time: Date) {
            for (isFable, points) in [(false, weekly), (true, fable)] {
                shared.record(account: "Shared", fable: isFable, used: points.last!.used, resetsAt: reset,
                              duration: week, source: source, at: time)
                shared.mergeSeries(account: "Shared", fable: isFable, points: points, resetsAt: reset, duration: week,
                                   source: source, at: time)
            }
        }
        pollShared(at: pollTime)
        let savedShared = shared.series
        precondition(savedShared[UsageHistory.key("Shared", fable: false)]?.points.count == 159
                     && savedShared[UsageHistory.key("Shared", fable: true)]?.points.count == 81,
                     "Keep all 80 Fable feed points and its current observation, with the rest for weekly")
        let originalInode = try FileManager.default.attributesOfItem(atPath: sharedFile.path)[.systemFileNumber] as? NSNumber
        for offset in [15.0, 30, 45] {
            pollShared(at: pollTime + offset)
            let inode = try FileManager.default.attributesOfItem(atPath: sharedFile.path)[.systemFileNumber] as? NSNumber
            precondition(!shared.savePending && shared.series == savedShared && originalInode != nil && inode == originalInode,
                         "An unchanged poll must preserve the capped series and never replace the file")
        }
        print("PASS 300 weekly and 80 older Fable measurements share 240 points with zero rewrites across 3 unchanged polls")

        let continuous = UsageHistory(file: nil)
        let lastTime = reset - UsageHistory.heartbeat
        for index in 0..<504 {
            continuous.record(account: "Full Week", used: 10 + Double(index) / 10, resetsAt: reset, duration: week,
                              source: source, at: start + Double(index) * UsageHistory.heartbeat)
        }
        let fullWeek = continuous.points(account: "Full Week", resetsAt: reset, duration: week, source: source)
        precondition(fullWeek.count == UsageHistory.capacity && fullWeek.first?.x == 0
                     && fullWeek.last?.x == lastTime.timeIntervalSince(start) / week
                     && zip(fullWeek, fullWeek.dropFirst()).allSatisfy { $1.x - $0.x < 0.04 },
                     "A full week of 20-minute readings must retain both ends and keep samples across the week")
        print("PASS 504 twenty-minute readings thin to 240 and retain the start and last reading of the week")

        // A failed write stays pending and retries on the next reading.
        let blocker = folder.appendingPathComponent("blocker")
        try Data("file".utf8).write(to: blocker)
        let failing = UsageHistory(file: blocker.appendingPathComponent("usage-history.json"))
        failing.record(account: "C", used: 5, resetsAt: reset, duration: week, source: source, at: start)
        precondition(failing.savePending, "A failed write must keep the save pending")
        try FileManager.default.removeItem(at: blocker)
        failing.record(account: "C", used: 5, resetsAt: reset, duration: week, source: source, at: start + 15)
        precondition(!failing.savePending && FileManager.default.fileExists(atPath: blocker.appendingPathComponent("usage-history.json").path),
                     "The next reading must retry and clear the pending save")
    }

    private static func verifyOverlayLayout() {
        let now = Date()
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let card = panel.usageOverlay.card
        card.now = now
        let pad = UsageOverlayView.padding
        let week = reading("Sample", .claude, hours: 168, used: 40, remaining: 84, weekly: true, now: now)
        let five = reading("Sample 5h", .claude, hours: 5, used: 100, remaining: 2, now: now)
        let fable = reading("Sample Fable", .claude, hours: 168, used: 100, remaining: 84, fable: true, now: now)
        panel.update([week, five, fable])

        for width in [476.0, 330.0] {
            for dark in [false, true] {
                card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                card.frame.size = card.fit(maxWidth: width)
                precondition(card.bounds.width == width, "\(card.bounds.width)")
                let image = render(card)
                let header = UsageOverlayView.headerHeight(width: width)

                // A full 100% shows all four characters in the 5h and Fable rows.
                let inner = width - 2 * pad - 20
                let extras = [five.resetLine(at: now) ?? "", card.fablePaceText(fable, weekly: week, at: now)]
                let needed = textSize("100%", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)).width
                for (index, extra) in extras.enumerated() {
                    let columns = UsageOverlayView.rowColumns(width: inner, extra: extra)
                    let top = header + 9 + 36 + 80 + CGFloat(index) * 15
                    let region = NSRect(x: pad + 10 + columns.percentX, y: top + 1, width: columns.percentWidth, height: 13)
                    guard let ink = inkBounds(image, region) else { preconditionFailure("No percent text, row \(index)") }
                    precondition(ink.maxX - ink.minX >= needed - 4,
                                 "100% truncated in row \(index) at \(width)pt dark=\(dark): \(ink.maxX - ink.minX) < \(needed)")
                }

                // The legend never overlaps the title or subtitle; it drops to a second row when it cannot fit.
                let titleEnd = pad + ceil(textSize("AI Usage", font: UsageOverlayView.titleFont).width) + 8
                let subtitleEnd = titleEnd + ceil(textSize(UsageOverlayView.subtitle, font: UsageOverlayView.smallFont).width)
                let first = inkColumns(image, NSRect(x: 0, y: 11, width: width, height: 18))
                precondition((first.filter { $0 <= subtitleEnd + 0.5 }.max() ?? 0) >= subtitleEnd - 4,
                             "The subtitle must not be cut at \(width)pt")
                let beyond = first.filter { $0 > subtitleEnd + 0.5 }
                if UsageOverlayView.legendOnSecondRow(width: width) {
                    precondition(beyond.isEmpty, "The legend leaked onto the title row at \(width)pt")
                    guard let legend = inkBounds(image, NSRect(x: 0, y: 31, width: width, height: 15)) else {
                        preconditionFailure("The legend is missing at \(width)pt")
                    }
                    precondition(legend.minX >= pad - 1 && legend.maxX <= width - pad + 1 && legend.maxX - legend.minX > 150,
                                 "The second row legend must fit at \(width)pt: \(legend)")
                } else {
                    precondition((beyond.first ?? .infinity) >= subtitleEnd + 8 && (beyond.last ?? 0) <= width - pad + 1,
                                 "The legend overlaps the subtitle at \(width)pt")
                }
            }
        }
        precondition(UsageOverlayView.legendOnSecondRow(width: 330) && !UsageOverlayView.legendOnSecondRow(width: 644),
                     "The legend drops below the title only when it does not fit")

        // Reset badges 154-168 hours out stay clear of the WEEKLY RESETS caption: the strip grows a margin
        // instead of moving a badge off its true time.
        let accounts: [(String, UsageReading.Provider)] = [("One", .feed(colorHex: "#3EAD84")), ("Two", .feed(colorHex: "#9B7FD8")),
                                                          ("Three", .feed(colorHex: "#5297CF"))]
        func resets(_ hours: [Double]) -> [UsageReading] {
            zip(accounts, hours).map { account, remaining in
                reading(account.0, account.1, hours: 168, used: 30, remaining: remaining, account: account.0,
                        weekly: true, now: now)
            }
        }
        for width in [476.0, 644.0] {
            for dark in [false, true] {
                card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let palette = card.docksidePalette
                panel.update(resets([60, 80, 100]))
                card.frame.size = card.fit(maxWidth: width)
                let middleHeight = card.bounds.height
                panel.update(resets([154, 160, 168]))
                card.frame.size = card.fit(maxWidth: width)
                let edge = render(card)
                let hours: [Double] = [154, 160, 168]
                let stripHeight = UsageOverlayView.timelineHeight(width: width - 2 * pad, hours: hours)
                precondition(card.bounds.height > middleHeight && stripHeight > 56,
                             "Badges under the caption must add top margin at \(width)pt")
                let strip = card.bounds.height - 12 - stripHeight
                let captionWidth = ceil(textSize("WEEKLY RESETS", font: .systemFont(ofSize: 9.5, weight: .semibold)).width + 13 * 0.6)
                let caption = NSRect(x: width - pad - captionWidth - 1, y: strip + 4, width: captionWidth + 2, height: 14)
                precondition(inkBounds(edge, caption) != nil, "The caption must be drawn")
                for (account, _) in accounts {
                    let provider = accounts.first { $0.0 == account }!.1
                    precondition(!hasColor(palette.provider(provider), in: edge, region: caption, tolerance: 0.05),
                                 "A badge overlaps the WEEKLY RESETS caption at \(width)pt dark=\(dark)")
                }
                precondition(hasColor(palette.provider(accounts[2].1), in: edge,
                                      region: NSRect(x: 0, y: strip + 8, width: width, height: stripHeight - 8), tolerance: 0.05),
                             "Badges near the edge must still draw")
            }
        }
    }

    /// Option C timeline: each badge sits at its true time on a strictly vertical stem; badges that would
    /// touch stack on the next tier up at their own time, so no stem ever leans.
    private static func verifyTimelineStems() {
        let now = Date()
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let card = panel.usageOverlay.card
        card.now = now
        let pad = UsageOverlayView.padding
        let width = 476.0, stripWidth = width - 2 * pad
        let accounts: [(String, UsageReading.Provider)] = [("One", .feed(colorHex: "#3EAD84")), ("Two", .feed(colorHex: "#9B7FD8")),
                                                          ("Three", .feed(colorHex: "#5297CF"))]
        func readings(_ hours: [Double]) -> [UsageReading] {
            zip(accounts, hours).map { account, remaining in
                reading(account.0, account.1, hours: 168, used: 30, remaining: remaining, account: account.0,
                        weekly: true, now: now)
            }
        }
        // Spread resets keep one tier; 6 hours apart is 15 points, closer than the 22 a badge pair needs.
        let cases: [(name: String, hours: [Double], tiers: [Int])] = [
            ("spread", [40, 80, 130], [0, 0, 0]), ("colliding", [60, 66, 72], [0, 1, 0])]
        for dark in [false, true] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let palette = card.docksidePalette
            for scenario in cases {
                panel.update(readings(scenario.hours))
                card.frame.size = card.fit(maxWidth: width)
                let image = render(card)
                let tierCount = (scenario.tiers.max() ?? 0) + 1
                let stripHeight = UsageOverlayView.timelineHeight(width: stripWidth, hours: scenario.hours)
                precondition(stripHeight == 56 + 22 * CGFloat(tierCount - 1),
                             "\(scenario.name): strip height \(stripHeight) for \(tierCount) tier(s)")
                let axisY = card.bounds.height - 12 - stripHeight + 37 + 22 * CGFloat(tierCount - 1)
                for (index, hours) in scenario.hours.enumerated() {
                    let x = pad + 12 + (stripWidth - 24) * CGFloat(hours / 168)
                    let tier = CGFloat(scenario.tiers[index])
                    let badgeBottom = axisY - 18 - 22 * tier + 10
                    let color = palette.provider(accounts[index].1)
                    // The badge sits on its own tier at its own time.
                    let box = NSRect(x: x - 4.5, y: badgeBottom - 15.5, width: 9, height: 9)
                    precondition(hasColor(color, in: image, region: box, tolerance: 0.06),
                                 "\(scenario.name) badge \(index) must sit at x=\(x) on tier \(tier)")
                    // Its stem is a single vertical line from the axis up to the badge.
                    let top = scenario.tiers[index] == 0 ? badgeBottom + 0.5 : axisY - 29
                    let rows = (top)...(axisY - 4.5)
                    let stem = NSRect(x: x - 1, y: rows.lowerBound, width: 2, height: rows.upperBound - rows.lowerBound)
                    let left = NSRect(x: x - 3.5, y: rows.lowerBound, width: 2, height: rows.upperBound - rows.lowerBound)
                    let right = NSRect(x: x + 1.5, y: rows.lowerBound, width: 2, height: rows.upperBound - rows.lowerBound)
                    let stemInk = inkRows(image, stem)
                    precondition(!stemInk.isEmpty && stemInk.count >= Int((rows.upperBound - rows.lowerBound) * 2 * 0.9),
                                 "\(scenario.name) badge \(index) needs an unbroken vertical stem at x=\(x)")
                    precondition(inkBounds(image, left) == nil && inkBounds(image, right) == nil,
                                 "\(scenario.name) badge \(index) has a stem leaning off x=\(x)")
                }
            }
        }
    }

    private static func verifyBubbleFiveHour() {
        let now = Date()
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        func cell(_ readings: [UsageReading]) -> NSBitmapImageRep {
            panel.update(readings)
            panel.place(leftOf: dock)
            panel.contentView!.layoutSubtreeIfNeeded()
            let meters = descendants(panel.contentView!).compactMap { $0 as? UsageMetersView }.first!
            meters.now = now
            return render(meters)
        }
        let five = reading("Sample 5h", .codex, hours: 5, used: 37, remaining: 2, now: now)
        let week = reading("Sample", .codex, hours: 168, used: 22, remaining: 84, weekly: true, now: now)
        let expired = reading("Sample 5h", .codex, hours: 5, used: 37, remaining: -0.5, now: now)
        let layout = BubblePanel.normalLayout(height: dock.frame.height, count: 1)
        precondition(layout.columnWidth == 84 && layout.inset == 13 && layout.gap == 16, "\(layout)")
        // Option A rows, measured from the top of a 50-point cell: tag beside the icon, percent top right,
        // weekly bar at 23-31, thin five-hour bar at 37-41.
        let tag = NSRect(x: layout.inset + 20, y: 4, width: 22, height: 15)
        let percent = NSRect(x: layout.inset + layout.columnWidth - 34, y: 3, width: 34, height: 17)
        let weeklyBar = NSRect(x: layout.inset - 3, y: 23, width: layout.columnWidth + 6, height: 8)
        let fiveBar = NSRect(x: layout.inset - 3, y: 36.5, width: layout.columnWidth + 6, height: 5)
        for dark in [false, true] {
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let only = cell([five])
            let live = cell([week, five])
            let dead = cell([week, expired])
            let weeklyOnly = cell([week])
            precondition(inkBounds(only, tag) != nil, "A five-hour-only account must show a 5h tag (dark=\(dark))")
            precondition(inkBounds(live, tag) == nil, "An account with a weekly window carries no 5h tag (dark=\(dark))")
            precondition(inkBounds(live, percent) != nil && inkBounds(only, percent) != nil, "The percent sits top right")
            precondition(inkBounds(only, weeklyBar).map { $0.maxX - $0.minX >= 80 } == true,
                         "The one bar spans the full cell width (dark=\(dark))")
            precondition(inkBounds(only, fiveBar) == nil, "A five-hour-only account draws a single bar (dark=\(dark))")
            precondition(inkBounds(live, fiveBar).map { $0.maxX - $0.minX >= 80 } == true,
                         "A live 5h window draws a full-width thin bar under the weekly one (dark=\(dark))")
            precondition(inkBounds(dead, fiveBar) == nil && inkBounds(weeklyOnly, fiveBar) == nil,
                         "No live 5h window means no thin bar (dark=\(dark))")
        }
    }

    private static func verifyIconlessPills() throws {
        let now = Date()
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let resets = [1.0, 2].map { BankedReset(kind: "full", title: "Full reset", expiresAt: now + $0 * 86400) }
        func cell(_ name: String, weekly: Bool, banked: Bool) -> (NSBitmapImageRep, DocksidePalette) {
            panel.update([UsageReading(label: weekly ? name : name + " 5h", provider: .openrouter,
                                       duration: weekly ? 7 * 86400 : 5 * 3600, used: 100,
                                       resetsAt: now + 3600, observedAt: now, stateIsOK: true, account: "OpenRouter",
                                       isWeekly: weekly, bankedResets: banked ? resets : nil)])
            panel.place(leftOf: dock)
            panel.contentView!.layoutSubtreeIfNeeded()
            let meters = descendants(panel.contentView!).compactMap { $0 as? UsageMetersView }.first!
            meters.now = now
            return (render(meters), meters.docksidePalette)
        }
        let layout = BubblePanel.normalLayout(height: dock.frame.height, count: 1)
        let row = NSRect(x: layout.inset - 1, y: 4, width: layout.columnWidth + 2, height: 15)
        for dark in [false, true] {
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for theme in DocksideTheme.allCases {
                panel.setTheme(theme)
                let (numberOnly, palette) = cell("", weekly: true, banked: false)
                precondition(palette.dark == dark, "The pill render must use the requested appearance")
                guard let digits = inkBounds(numberOnly, row) else {
                    preconditionFailure("100% must be visible in \(theme), dark=\(dark), size=\(numberOnly.size)")
                }
                let number = NSRect(x: digits.minX - 2, y: row.minY, width: row.maxX - digits.minX + 2, height: row.height)
                let labels = NSRect(x: row.minX, y: row.minY, width: number.minX - row.minX, height: row.height)
                // The upper half of the label distinguishes a visible letter from a bare ellipsis.
                let name = NSRect(x: row.minX, y: row.minY, width: 10, height: 7)
                for (weekly, banked) in [(true, true), (false, false), (false, true)] {
                    let (image, palette) = cell("OpenRouter", weekly: weekly, banked: banked)
                    precondition(regionPixels(image, number) == regionPixels(numberOnly, number),
                                 "OpenRouter labels must leave a clear gap before 100% (\(theme), dark=\(dark))")
                    precondition(inkBounds(image, name) != nil, "The iconless account must show its name (\(theme), dark=\(dark))")
                    if banked {
                        precondition(hasColor(palette.resetText, in: image, region: labels, tolerance: 0.09),
                                     "The reset badge must appear left of 100% (\(theme), dark=\(dark))")
                    }
                    if !weekly {
                        let tag = palette.legible(palette.fiveHour(.openrouter))
                        precondition(hasColor(tag, in: image, region: labels, tolerance: 0.09),
                                     "The 5h tag must appear left of 100% (\(theme), dark=\(dark))")
                    }
                    if !weekly && banked {
                        try save(image, name: "openrouter-100-\(theme.rawValue)-\(dark ? "dark" : "light")")
                    }
                }
            }
        }
        print("PASS OpenRouter 100%, 5h and ↻2 stay legible and clear of the percentage in all four themes and both appearances")
    }

    private static func verifyPaceAndProjection() {
        let now = Date()
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let card = panel.usageOverlay.card
        card.now = now
        // Fable has used 52% of a window that is 18% elapsed, while the week is 75% elapsed.
        let week = reading("Sample", .claude, hours: 168, used: 40, remaining: 42, weekly: true, now: now)
        let fable = reading("Sample Fable", .claude, hours: 168, used: 52, remaining: 168 * 0.82, fable: true, now: now)
        precondition(fable.verdictLine(at: now) == "34% over pace", fable.verdictLine(at: now) ?? "nil")
        precondition(card.fablePaceText(fable, weekly: week, at: now) == "▲34 pace",
                     "Fable pace must use its own window: \(card.fablePaceText(fable, weekly: week, at: now))")
        let own = reading("Sample Fable", .claude, hours: 168, used: 10, remaining: 84, fable: true, now: now)
        precondition(card.fablePaceText(own, weekly: week, at: now) == "▼40 pace")

        // The projection draws whenever the window has begun, even at 0% use and 1% elapsed.
        let color = DocksidePalette(dark: true).provider(.codex)
        for used in [0.0, 0.4] {
            panel.update([reading("Sample", .codex, hours: 168, used: used, remaining: 168 * 0.99, weekly: true, now: now)])
            card.appearance = NSAppearance(named: .darkAqua)
            card.frame.size = card.fit(maxWidth: 476)
            let image = render(card)
            let axis = UsageOverlayView.headerHeight(width: 476) + 9 + 36 + 5 + 60
            precondition(hasColor(color, in: image, region: NSRect(x: 150, y: axis - 70, width: 310, height: 80), tolerance: 0.1),
                         "The projection must draw at \(used)% used and 1% elapsed")
        }
    }

    private static func verifySparkOverlay() {
        let now = Date()
        let time = UsageDate.format(now)
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let card = panel.usageOverlay.card
        card.now = now
        card.appearance = NSAppearance(named: .darkAqua)
        panel.update([])
        let header = UsageOverlayView.headerHeight(width: 476)
        let speedRow = NSRect(x: 250, y: header + 12, width: 202, height: 14)

        // An offline Spark keeps its last speed on screen.
        let offline = status("""
            {"reachable":false,"models":["Sample Model"],"tps":41.8,"running":0,"waiting":0,
             "lanes_total":6,"lanes_ours":3,"checked_at":"\(time)"}
            """)
        panel.updateSpark(offline, at: now)
        card.frame.size = card.fit(maxWidth: 476)
        guard let cached = inkBounds(render(card), speedRow), cached.maxX - cached.minX >= 50 else {
            preconditionFailure("An offline Spark must show its cached speed")
        }

        panel.updateSpark(nil)
        let busyTime = now - 45
        let busyStamp = UsageDate.format(busyTime)
        panel.updateSpark(status("""
            {"reachable":true,"models":["Sample Model"],"tps":41.8,"tps_at":"\(busyStamp)","checked_at":"\(busyStamp)",
             "running":2,"waiting":0,"lanes_total":6,"lanes_ours":3}
            """), at: busyTime)
        for age in [30.0, 15, 0] {
            let received = now - age
            panel.updateSpark(status("""
                {"reachable":true,"models":["Sample Model"],"tps":41.8,"running":0,"waiting":0,
                 "lanes_total":6,"lanes_ours":3,"checked_at":"\(UsageDate.format(received))"}
                """), at: received)
        }
        precondition(panel.speedSamples(at: now).map { $0.value?.decode } == [41.8, nil, nil, nil],
                     "Three idle replies with untimestamped cached speed must add three chart gaps")
        precondition((card.accessibilityValue() as? String)?.contains("41.8 tokens per second last") == true)
        precondition(inkBounds(render(card), speedRow).map { $0.maxX - $0.minX } == cached.maxX - cached.minX,
                     "The idle Spark card must still render its cached speed")

        // Plotted samples are a cached speed too (the fallback average), so clear them for the placeholder case.
        panel.updateSpark(nil)
        panel.updateSpark(status("""
            {"reachable":false,"models":["Sample Model"],"running":0,"waiting":0,"lanes_total":6,"checked_at":"\(time)"}
            """), at: now)
        card.frame.size = card.fit(maxWidth: 476)
        precondition((inkBounds(render(card), speedRow).map { $0.maxX - $0.minX } ?? 0) < 40,
                     "With no cached speed the Spark shows only a placeholder")

        // A long model name shortens before the occupancy text does.
        let long = status("""
            {"reachable":true,"models":["\(String(repeating: "samplemodelname", count: 8))"],"tps":41.8,
             "tps_at":"\(time)","checked_at":"\(time)","running":2,"waiting":1,"lanes_total":6,"lanes_ours":3}
            """)
        let rest = " · \(long.stateText(at: now)) · \(long.waiting) waiting"
        precondition(rest.contains("2 of 6 busy"))
        let width: CGFloat = 428
        let widths = UsageOverlayView.subtitleWidths(bold: long.models[0], rest: rest, width: width)
        let restWidth = ceil(textSize(rest, font: .systemFont(ofSize: 10.5)).width) + 1
        precondition(widths.rest == restWidth && widths.name + widths.rest <= width
                     && widths.name < textSize(long.models[0], font: .systemFont(ofSize: 10.5, weight: .semibold)).width,
                     "The model must shorten and leave the occupancy text whole: \(widths)")
        panel.updateSpark(long, at: now)
        card.frame.size = card.fit(maxWidth: 476)
        let band = NSRect(x: 24, y: header + 29, width: 428, height: 14)
        guard let subtitle = inkBounds(render(card), band), subtitle.maxX >= 436 else {
            preconditionFailure("The Spark subtitle must reach the tile's right edge")
        }

        // A Spark reporting zero lanes draws nothing for lanes and says so, in the overlay and every bubble stage.
        let empty = status("""
            {"reachable":true,"models":["Sample Model"],"tps":12.5,"tps_at":"\(time)","checked_at":"\(time)",
             "running":0,"waiting":0,"lanes_total":0,"lanes_ours":0}
            """)
        precondition(empty.lanesTotal == 0 && empty.stateText(at: now) == "no lanes")
        panel.updateSpark(empty, at: now)
        card.frame.size = card.fit(maxWidth: 476)
        _ = render(card)
        precondition((card.accessibilityValue() as? String)?.contains("0 lanes") == true)
        panel.place(leftOf: dock)
        panel.contentView!.layoutSubtreeIfNeeded()
        let meters = descendants(panel.contentView!).compactMap { $0 as? UsageMetersView }.first!
        meters.now = now
        for stage in [DockStage.normal, .compact, .pinchedPlus, .pinched, .micro] {
            meters.stage = stage
            _ = render(meters)
        }
    }

    // MARK: v0.7.3 split telemetry

    private static func sparkJSON(running: Int, waiting: Int, total: Int, reachable: Bool = true, tps: Double = 41.8,
                                  at date: Date, model: String = "sample-model-flash-1017") -> SparkStatus {
        let time = UsageDate.format(date)
        return status("""
            {"reachable":\(reachable),"models":["\(model)"],"tps":\(tps),"tps_at":"\(time)","checked_at":"\(time)",
             "running":\(running),"waiting":\(waiting),"lanes_total":\(total),"lanes_ours":\(min(3, total))}
            """)
    }

    /// Runs of `color` along the one row (or column) of `region` that holds the most of them, as pixel ranges.
    private static func colorRuns(_ image: NSBitmapImageRep, _ color: NSColor, region: NSRect,
                                  horizontal: Bool) -> [Range<Int>] {
        guard let expected = color.usingColorSpace(.sRGB) else { return [] }
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let rows = pixelRange(region.minY, region.maxY, scale: scale, limit: image.pixelsHigh)
        let columns = pixelRange(region.minX, region.maxX, scale: scale, limit: image.pixelsWide)
        var rgba = [Int](repeating: 0, count: 4)
        func lit(_ x: Int, _ y: Int) -> Bool {
            image.getPixel(&rgba, atX: x, y: y)
            return rgba[3] > 204 && abs(CGFloat(rgba[0]) / 255 - expected.redComponent) < 0.06
                && abs(CGFloat(rgba[1]) / 255 - expected.greenComponent) < 0.06
                && abs(CGFloat(rgba[2]) / 255 - expected.blueComponent) < 0.06
        }
        var best: [Range<Int>] = []
        for line in horizontal ? Array(rows) : Array(columns) {
            var runs: [Range<Int>] = []
            var start: Int?
            let span = horizontal ? columns : rows
            for position in span {
                let on = horizontal ? lit(position, line) : lit(line, position)
                if on, start == nil { start = position }
                if !on, let begin = start { runs.append(begin..<position); start = nil }
            }
            if let begin = start { runs.append(begin..<span.upperBound) }
            if runs.count > best.count { best = runs }
        }
        return best
    }

    private static func requireUniform(_ runs: [Range<Int>], count: Int, _ what: String) {
        precondition(runs.count == count, "\(what): expected \(count) lanes, found \(runs.count): \(runs)")
        let sizes = runs.map(\.count)
        precondition((sizes.max() ?? 0) - (sizes.min() ?? 0) <= 1, "\(what): lane sizes differ \(sizes)")
        let gaps = zip(runs, runs.dropFirst()).map { $1.lowerBound - $0.upperBound }
        precondition(gaps.allSatisfy { $0 > 0 } && (gaps.max() ?? 0) - (gaps.min() ?? 0) <= 1,
                     "\(what): lane gaps differ \(gaps), a center gap must not stand out")
    }

    private static func verifySplitLanes() throws {
        let now = Date()
        // Lane math: Auto follows the reported count, a manual count clamps to 1...16, busy sessions past the last
        // drawn lane roll into the waiting count, and an offline Spark never claims a queue.
        let auto = SparkLanes(sparkJSON(running: 2, waiting: 1, total: 6, at: now), setting: 0)
        precondition((auto.reported, auto.shown, auto.lit, auto.hiddenBusy, auto.extraWaiting) == (6, 6, 2, 0, 1), "\(auto)")
        let fewer = SparkLanes(sparkJSON(running: 5, waiting: 1, total: 6, at: now), setting: 2)
        precondition((fewer.shown, fewer.lit, fewer.hiddenBusy, fewer.extraWaiting) == (2, 2, 3, 4), "\(fewer)")
        let more = SparkLanes(sparkJSON(running: 2, waiting: 0, total: 4, at: now), setting: 9)
        precondition((more.shown, more.lit, more.hiddenBusy, more.extraWaiting) == (9, 2, 0, 0), "\(more)")
        precondition(SparkLanes(sparkJSON(running: 0, waiting: 0, total: 30, at: now), setting: 0).shown == 16
                     && SparkLanes(sparkJSON(running: 0, waiting: 0, total: 16, at: now), setting: 0).shown == 16
                     && SparkLanes(sparkJSON(running: 0, waiting: 0, total: 4, at: now), setting: 99).shown == 16
                     && SparkLanes(sparkJSON(running: 0, waiting: 0, total: 4, at: now), setting: 1).shown == 1)
        let over = SparkLanes(sparkJSON(running: 20, waiting: 1, total: 20, at: now), setting: 0)
        precondition((over.shown, over.lit, over.hiddenBusy, over.extraWaiting) == (16, 16, 4, 5), "\(over)")
        let down = SparkLanes(sparkJSON(running: 3, waiting: 2, total: 6, reachable: false, at: now), setting: 2)
        precondition(down.lit == 0 && down.extraWaiting == 0 && down.hiddenBusy == 0, "\(down)")

        // Every stage draws its lanes with one gap, whatever the lane count (the old drawing left a wider center gap).
        let icon: NSImage? = nil
        for dark in [true, false] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            let palette = DocksidePalette(dark: dark)
            let scale = 4
            for total in [4, 6, 8, 12, 16] {
                let busy = sparkJSON(running: total, waiting: 0, total: total, at: now)
                let cell = NSRect(x: 0, y: 0, width: 90, height: 50)
                let normal = drawImage(size: cell.size, scale: scale, appearance: appearance) { _ in
                    SparkDrawing.normal(busy, in: cell, scale: 1, theme: .glass, palette: palette, icon: icon, at: now)
                }
                requireUniform(colorRuns(normal, palette.spark, region: NSRect(x: 0, y: 20, width: 90, height: 12),
                                         horizontal: true), count: total, "Normal stage, \(total) lanes, dark=\(dark)")
            }
            let busy = sparkJSON(running: 4, waiting: 0, total: 4, at: now)
            let compactCell = NSRect(x: 0, y: 0, width: 60, height: 50)
            let compact = drawImage(size: compactCell.size, scale: scale, appearance: appearance) { _ in
                SparkDrawing.compact(busy, in: compactCell, scale: 1, palette: palette, icon: icon)
            }
            requireUniform(colorRuns(compact, palette.spark, region: NSRect(x: 0, y: 38, width: 60, height: 10),
                                     horizontal: true), count: 4, "Compact stage, dark=\(dark)")
            let microSize = NSSize(width: 40, height: 20)
            let micro = drawImage(size: microSize, scale: scale, appearance: appearance) { _ in
                SparkDrawing.micro(busy, center: NSPoint(x: 20, y: 10), palette: palette)
            }
            requireUniform(colorRuns(micro, palette.spark, region: NSRect(x: 0, y: 4, width: 40, height: 12),
                                     horizontal: true), count: 4, "Micro stage, dark=\(dark)")
            let pinchedSize = NSSize(width: 40, height: 50)
            let pinched = drawImage(size: pinchedSize, scale: scale, appearance: appearance) { _ in
                SparkDrawing.pinched(busy, center: NSPoint(x: 20, y: 25), height: 50, palette: palette)
            }
            requireUniform(colorRuns(pinched, palette.spark, region: NSRect(x: 14, y: 0, width: 12, height: 50),
                                     horizontal: false), count: 4, "Pinched stage, dark=\(dark)")

            // The "+N" pill: solid Spark green with its own ink, beside the bolt; absent when nothing waits.
            let ink = SparkDrawing.pillInk(palette)
            func pillCell(running: Int, waiting: Int, setting: Int = 0) -> NSBitmapImageRep {
                let status = sparkJSON(running: running, waiting: waiting, total: 6, at: now)
                let cell = NSRect(x: 0, y: 0, width: 90, height: 50)
                return drawImage(size: cell.size, scale: scale, appearance: appearance) { _ in
                    SparkDrawing.normal(status, lanes: setting, in: cell, scale: 1, theme: .glass, palette: palette,
                                        icon: icon, at: now)
                }
            }
            let pillRegion = NSRect(x: 14, y: 3, width: 36, height: 15)
            let queued = pillCell(running: 2, waiting: 3)
            precondition(hasColor(palette.spark, in: queued, region: pillRegion) && hasColor(ink, in: queued, region: pillRegion, tolerance: 0.05),
                         "Waiting sessions draw a solid green +N pill with its own ink (dark=\(dark))")
            let quiet = pillCell(running: 2, waiting: 0)
            precondition(!hasColor(palette.spark, in: quiet, region: pillRegion) && !hasColor(ink, in: quiet, region: pillRegion, tolerance: 0.05),
                         "No waiting sessions means no pill (dark=\(dark))")
            let rolled = pillCell(running: 5, waiting: 0, setting: 2)
            precondition(hasColor(palette.spark, in: rolled, region: pillRegion),
                         "Busy sessions past the last drawn lane count toward the pill (dark=\(dark))")
            precondition(firstRedPixel(queued) == nil && firstRedPixel(rolled) == nil, "The pill is never red (dark=\(dark))")
        }

        // The words match: the overlay subtitle and accessibility value carry busy, queued and the waiting count.
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        panel.update([])
        panel.updateSpark(sparkJSON(running: 5, waiting: 1, total: 6, at: now), at: now)
        panel.setSparkDisplay(lanes: 2, historyMinutes: 30)
        let words = panel.usageOverlay.card.accessibilityValue() as? String ?? ""
        precondition(words.contains("+4") || words.contains("4 waiting") || words.contains("4 queued"), words)
        panel.setSparkDisplay(lanes: 0, historyMinutes: 30)
        print("PASS Spark lanes keep one gap in every stage, the +N pill shows waiting and rolled-up sessions, and Auto and manual counts add up")
    }

    private static func mouseEvent(_ type: NSEvent.EventType, in view: NSView, at point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window?.windowNumber ?? 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private static func pressEscape(in window: NSWindow, until condition: () -> Bool) async {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                                     isARepeat: false, keyCode: 53)!
        NSApp.postEvent(event, atStart: false)
        await pump(until: condition)
    }

    private static func settle(_ seconds: TimeInterval) async {
        let end = Date() + seconds
        while Date() < end {
            pumpAppKit()
            await Task.yield()
        }
    }

    private static func verifySplitZoom() async throws {
        let now = Date()
        let machine = MachineWindow(
            used: 76, tokens: 9_000_000,
            machines: [MachineShare(name: "laptop", tokens: 6_000_000, share: 0.667, percent: 50.7),
                       MachineShare(name: "mini", tokens: 3_000_000, share: 0.333, percent: 25.3)],
            history: [PastWindow(startsAt: now - 14 * 86400, resetsAt: now - 7 * 86400, used: 64, tokens: 7_000_000),
                      PastWindow(startsAt: now - 21 * 86400, resetsAt: now - 14 * 86400, used: 48, tokens: 5_000_000)])
        let telemetry = AccountTelemetry(
            verdict: "back_off", reason: "0.3 days ahead", headroomRatio: 0.62, source: "fixture", ageSeconds: 132,
            machineUsage: MachineUsage(sevenDay: machine, fiveHour: machine),
            drawGuard: DrawGuard(allowed: true, sweep: true, sweepHours: 24, reserveFor: ["mini", "laptop"],
                                 hoursLeft: 16.2, fiveHourMax: 50))
        let readings = usage(at: now, telemetry: telemetry)
        let history = UsageHistory(file: nil)
        seedHistory(history, readings.filter { $0.account != "Claude" }, at: now)
        // The telemetry account has no reading before day three, so its chart opens with a dashed lead-in.
        if let weekly = readings.first(where: { $0.account == "Claude" && $0.isWeekly }), let reset = weekly.resetsAt {
            let start = reset.addingTimeInterval(-7 * 86400)
            for step in 0..<10 {
                history.record(account: "Claude", fable: false, used: 30 + Double(step) * 5, resetsAt: reset,
                               duration: 7 * 86400, source: UsageHistory.sourceID(nil),
                               at: start.addingTimeInterval(3 * 86400 + Double(step) * 7200))
            }
        }
        let panel = BubblePanel(usageHistory: history)
        defer { panel.stop() }
        panel.update(readings)
        for minute in stride(from: 130, through: 0, by: -1) {
            let at = now - Double(minute) * 60
            panel.updateSpark(sparkJSON(running: 3, waiting: 2, total: 6, tps: 30 + Double(minute % 17), at: at), at: at)
        }
        panel.place(leftOf: dock)
        panel.setSparkDisplay(lanes: 0, historyMinutes: 30)

        // Spark History: -15 min by default, up to -2 hr, with every sample kept in a 600-sample buffer.
        precondition(UsageOverlayView.axisLabel(30) == "−30 min" && UsageOverlayView.axisLabel(120) == "−2 hr"
                     && UsageOverlayView.axisLabel(75) == "−1h 15m" && UsageOverlayView.axisLabel(15) == "−15 min")
        let thirty = panel.windowedSpeedSamples(at: now).count
        precondition((29...31).contains(thirty), "30 minutes keeps about 31 minute samples, saw \(thirty)")
        panel.setSparkDisplay(lanes: 0, historyMinutes: 120)
        let twoHours = panel.windowedSpeedSamples(at: now).count
        precondition((119...121).contains(twoHours), "120 minutes keeps about 121 minute samples, saw \(twoHours)")
        panel.setSparkDisplay(lanes: 0, historyMinutes: 30)
        let buffer = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { buffer.stop() }
        var buffered = now
        for minute in 1...1300 {
            buffered = now + Double(minute) * 60
            buffer.updateSpark(sparkJSON(running: 3, waiting: 2, total: 6, at: buffered), at: buffered)
        }
        precondition(buffer.storedSpeedSamples(at: buffered).count == 1200, "The Spark buffer holds exactly 1200 samples")
        precondition(UsageOverlayView.axisLabel(30) == "−30 min")

        // Click-to-zoom, with the pointer held where it is so the check can also prove the overlay stays put.
        let away = NSPoint(x: 1800, y: 900)
        var pointer = away
        panel.pointerLocation = { pointer }
        panel.openHoverCard()
        let overlay = panel.usageOverlay
        let card = overlay.card
        card.now = now
        // The check never depends on the host's Reduce Motion setting; the quiet path is tested on its own below.
        card.transition.reduceMotion = { false }
        precondition(overlay.isVisible && card.zoom == nil && !overlay.isWatchingEscape)
        let key = card.groups.first { $0.telemetry != nil }!.key
        let overviewWidth = card.frame.width
        let overviewFrame = overlay.frame
        func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }
        func click(_ point: NSPoint) { card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: point)) }
        func move(_ point: NSPoint) { card.mouseMoved(with: mouseEvent(.mouseMoved, in: card, at: point)) }

        let tile = card.zoomTargets().first { !$0.isBadge && $0.zoom == .account(key) }!
        // Clicking happens with the pointer over the card, so the pointer is held on the tile.
        pointer = NSPoint(x: overlay.frame.midX, y: overlay.frame.minY + 20)
        move(center(tile.rect))
        precondition(card.hoverTarget == .tile(.account(key)), "Hovering a tile highlights it")
        click(center(tile.rect))
        precondition(card.zoom == .account(key) && card.frame.width == 644 && overlay.isWatchingEscape,
                     "Clicking a tile zooms to 644 points and watches Esc")
        precondition(overlay.frame == overviewFrame,
                     "Zooming an account tile keeps the panel's origin and size: \(overlay.frame) vs \(overviewFrame)")
        var images: [String: NSBitmapImageRep] = [:]
        for dark in [true, false] {
            let mode = dark ? "dark" : "light"
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let image = render(card)
            images["account-" + mode] = image
            try save(image, name: "zoom-account-" + mode)
            precondition(firstRedPixel(image, minimumChroma: 60) == nil, "Account zoom has no red (\(mode)) \(String(describing: firstRedPixel(image, minimumChroma: 60)))")
            precondition(hasColor(DocksidePalette(dark: dark).amber, in: image), "The back-off verdict chip is amber (\(mode))")
        }
        // Hover scrub: measured history shows a reading, the dashed lead-in says there is none yet.
        let chart = card.zoomChart(.account(key))
        precondition(chart.height >= UsageOverlayView.zoomChartHeight && chart.maxY < card.bounds.height - 120,
                     "The account chart fills the stationary canvas above the ledger and footer: \(chart) in \(card.bounds)")
        for y in [chart.minY + 1, chart.maxY - 1] {
            let edge = NSPoint(x: chart.minX + 34 + (chart.width - 44) * 0.6, y: y)
            precondition(!card.scrubLines(at: edge).isEmpty, "The account scrub tracks the full chart height (y=\(y))")
        }
        let plotWidth = chart.width - 34 - 10
        let early = NSPoint(x: chart.minX + 34 + plotWidth * 0.05, y: chart.midY)
        let later = NSPoint(x: chart.minX + 34 + plotWidth * 0.6, y: chart.midY)
        move(early)
        precondition(card.scrub != nil && card.scrubLines(at: early).contains { $0.contains("no reading yet") },
                     "The lead-in scrub says there is no reading yet: \(card.scrubLines(at: early))")
        move(later)
        let measured = card.scrubLines(at: later)
        precondition(measured.contains { $0.contains("%") && !$0.contains("no reading") } && measured.contains { $0.contains("Even pace") },
                     "A measured scrub shows usage and the even pace: \(measured)")
        for dark in [true, false] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            precondition(firstRedPixel(render(card), minimumChroma: 60) == nil, "The scrub tooltip has no red")
        }
        // The Esc key leaves the zoom; so does the "← All" pill.
        await pressEscape(in: overlay) { card.zoom == nil }
        precondition(overlay.frame == overviewFrame, "Esc back to the overview keeps the panel frame: \(overlay.frame)")
        precondition(card.zoom == nil && card.frame.width == overviewWidth && !overlay.isWatchingEscape && overlay.isVisible,
                     "Esc returns to the overview and stops watching: zoom=\(String(describing: card.zoom)) width=\(card.frame.width)/\(overviewWidth) watching=\(overlay.isWatchingEscape) visible=\(overlay.isVisible)")
        click(center(tile.rect))
        precondition(card.zoom == .account(key))
        move(center(card.backRect))
        precondition(card.hoverTarget == .back)
        click(center(card.backRect))
        precondition(card.zoom == nil && !overlay.isWatchingEscape, "The back pill returns to the overview")
        // A timeline badge opens the same account.
        guard let badge = card.zoomTargets().first(where: { $0.isBadge }) else { preconditionFailure("No timeline badges") }
        move(center(badge.rect))
        precondition(card.hoverTarget == .badge(badge.zoom))
        click(center(badge.rect))
        precondition(card.zoom == badge.zoom && card.frame.width == 644 && overlay.frame == overviewFrame,
                     "A timeline badge zooms inside the same panel frame: \(overlay.frame) vs \(overviewFrame)")
        precondition(card.transition.lastOrigin == badge.rect, "The badge zoom grows from the clicked badge")
        await pressEscape(in: overlay) { card.zoom == nil }
        precondition(card.zoom == nil)

        // Spark zoom: lanes, queue, a settings pill, and the chosen history length on the axis.
        let sparkTile = card.zoomTargets().first { $0.zoom == .spark }!
        click(center(sparkTile.rect))
        precondition(card.zoom == .spark && card.frame.width == 644 && overlay.frame == overviewFrame,
                     "The Spark zoom keeps the panel frame: \(overlay.frame) vs \(overviewFrame)")
        var openedSettings = false
        panel.onOpenSparkSettings = { openedSettings = true }
        for dark in [true, false] {
            let mode = dark ? "dark" : "light"
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let image = render(card)
            try save(image, name: "zoom-spark-" + mode)
            precondition(firstRedPixel(image, minimumChroma: 60) == nil, "Spark zoom has no red (\(mode))")
            precondition(hasColor(DocksidePalette(dark: dark).spark, in: image), "Spark zoom uses Spark green (\(mode))")
        }
        let sparkChart = card.zoomChart(.spark)
        precondition(sparkChart.height >= UsageOverlayView.zoomChartHeight, "The Spark chart fills the canvas: \(sparkChart)")
        for y in [sparkChart.minY + 1, sparkChart.maxY - 1] {
            let edge = NSPoint(x: sparkChart.minX + 34 + (sparkChart.width - 44) * 0.6, y: y)
            precondition(!card.scrubLines(at: edge).isEmpty, "The Spark scrub tracks the full chart height (y=\(y))")
        }
        let sparkPoint = NSPoint(x: sparkChart.minX + 34, y: sparkChart.midY)
        precondition(card.scrubLines(at: sparkPoint).first == "−30 min", "\(card.scrubLines(at: sparkPoint))")
        panel.setSparkDisplay(lanes: 0, historyMinutes: 120)
        precondition(card.sparkMinutes == 120 && card.scrubLines(at: sparkPoint).first == "−120 min",
                     "The Spark zoom follows Spark History: \(card.scrubLines(at: sparkPoint))")
        panel.setSparkDisplay(lanes: 0, historyMinutes: 30)
        guard let config = card.configRect else { preconditionFailure("The Spark zoom must offer a lanes settings pill") }
        move(center(config))
        precondition(card.hoverTarget == .config)
        click(center(config))
        precondition(openedSettings, "The lanes pill opens Settings")
        await pressEscape(in: overlay) { card.zoom == nil }
        precondition(card.zoom == nil)

        // The overlay never closes under a pointer that has not moved, but does close for one that really left.
        // The zoomed panel keeps the overview's frame, so a pointer in the overview's top strip stays inside it.
        pointer = NSPoint(x: overviewFrame.midX, y: overviewFrame.maxY - 6)
        click(center(tile.rect))
        precondition(card.zoom == .account(key))
        precondition(overlay.frame == overviewFrame && overlay.frame.contains(pointer),
                     "The zoomed panel keeps the pointer inside: \(overlay.frame) vs \(pointer)")
        panel.pointerLeftHoverCard()
        await settle(0.9)
        precondition(overlay.isVisible && card.zoom == .account(key),
                     "A pointer that did not move since the zoom must not close the overlay")
        panel.pointerLocation = { NSPoint(x: overlay.frame.midX, y: overlay.frame.midY) }
        panel.pointerLeftHoverCard()
        await settle(0.6)
        precondition(overlay.isVisible, "A pointer over the overlay keeps it open")
        panel.pointerLocation = { NSPoint(x: 1700, y: 800) }
        panel.pointerLeftHoverCard()
        await pump(until: { !overlay.isVisible })
        precondition(card.zoom == nil && !overlay.isWatchingEscape, "Leaving resets the zoom and removes the Esc monitor")

        // Esc while a close is already pending must not cancel it: the overlay still goes away.
        panel.pointerLocation = { pointer }
        pointer = away
        panel.openHoverCard()
        pointer = NSPoint(x: overlay.frame.midX, y: overlay.frame.minY + 20)
        click(center(tile.rect))
        precondition(card.zoom == .account(key) && overlay.isWatchingEscape)
        pointer = away
        panel.pointerLeftHoverCard()
        await pressEscape(in: overlay) { card.zoom == nil }
        await pump(until: { !overlay.isVisible })
        precondition(!overlay.isVisible && card.zoom == nil && !overlay.isWatchingEscape,
                     "Esc during a pending close must not strand the overlay open")
        // Esc with the pointer already outside (no leave event came) schedules its own close.
        pointer = away
        panel.openHoverCard()
        pointer = NSPoint(x: overlay.frame.midX, y: overlay.frame.minY + 20)
        click(center(tile.rect))
        precondition(card.zoom == .account(key) && overlay.isWatchingEscape)
        pointer = away
        await pressEscape(in: overlay) { card.zoom == nil }
        await pump(until: { !overlay.isVisible })
        precondition(!overlay.isVisible && card.zoom == nil,
                     "Esc with the pointer already outside must not strand the overlay open")
        // Hiding resets the zoom too, and Esc then does nothing.
        panel.pointerLocation = { away }
        panel.openHoverCard()
        click(center(tile.rect))
        precondition(card.zoom != nil && overlay.isWatchingEscape)
        overlay.hide()
        precondition(card.zoom == nil && !overlay.isWatchingEscape, "Hiding the overlay resets the zoom")
        panel.openHoverCard()
        precondition(card.zoom == nil && card.frame.width == overviewWidth, "The next hover opens on the overview")

        // v0.7.4: the tile-to-zoom animation grows from the clicked tile inside the stationary panel and cleans up after itself.
        panel.pointerLocation = { NSPoint(x: overlay.frame.midX, y: overlay.frame.midY) }
        let transition = card.transition
        precondition(overlay.frame == overviewFrame && !transition.isActive && transition.layerCount == 0)
        let hostHeight = card.bounds.height
        func flipped(_ rect: NSRect) -> CGPoint { CGPoint(x: rect.midX, y: hostHeight - rect.midY) }
        func animation(_ layer: CALayer?, _ key: String) -> CABasicAnimation {
            guard let found = layer?.animation(forKey: key) as? CABasicAnimation else { preconditionFailure("Missing \(key) animation") }
            return found
        }
        let started = transition.startedCount, completed = transition.completedCount, cancelled = transition.cancelledCount
        click(center(tile.rect))
        precondition(transition.isActive && transition.startedCount == started + 1 && transition.layerCount == 2,
                     "Zooming in starts the overlay layers")
        precondition(transition.lastOrigin == tile.rect, "The zoom-in is anchored to the clicked tile: \(String(describing: transition.lastOrigin))")
        let grow = animation(transition.foreground, "position")
        precondition((grow.fromValue as? NSValue)?.pointValue == flipped(tile.rect), "The card starts at the tile's center")
        precondition(animation(transition.foreground, "transform.scale.x").fromValue as? CGFloat == tile.rect.width / card.bounds.width
                     || (animation(transition.foreground, "transform.scale.x").fromValue as? Double).map({ abs($0 - Double(tile.rect.width / card.bounds.width)) < 1e-9 }) == true,
                     "The card starts at the tile's width")
        precondition(animation(transition.foreground, "cornerRadius").fromValue as? CGFloat == 10
                     || (animation(transition.foreground, "cornerRadius").fromValue as? Double) == 10, "The card starts with the tile's corners")
        precondition(animation(transition.background, "opacity").toValue as? Float == 0
                     || (animation(transition.background, "opacity").toValue as? Double) == 0, "The overview fades out")
        precondition(transition.foreground?.cornerRadius == 0 && transition.foreground?.opacity == 1,
                     "The zoomed card ends full size and fully opaque")
        precondition(overlay.frame == overviewFrame, "The panel does not move while the card grows")
        await pump(until: { !transition.isActive })
        precondition(transition.completedCount == completed + 1 && transition.layerCount == 0 && card.zoom == .account(key),
                     "The zoom-in finishes and removes every layer: completed \(transition.completedCount)/\(completed) cancelled \(transition.cancelledCount)/\(cancelled) layers \(transition.layerCount) zoom \(String(describing: card.zoom))")

        let beforeBack = transition.startedCount
        click(center(card.backRect))
        precondition(card.zoom == nil && transition.isActive && transition.startedCount == beforeBack + 1)
        precondition(transition.lastOrigin == tile.rect, "The zoom-out returns to the same tile: \(String(describing: transition.lastOrigin))")
        let shrink = animation(transition.foreground, "position")
        precondition((shrink.toValue as? NSValue)?.pointValue == flipped(tile.rect), "The card shrinks into the tile's center")
        precondition(transition.foreground?.opacity == 0 && transition.foreground?.cornerRadius == 10,
                     "The zoomed card ends faded with the tile's corners")
        await pump(until: { !transition.isActive })
        precondition(transition.layerCount == 0 && overlay.frame == overviewFrame, "The zoom-out leaves the overview and the same frame")

        // A new click, Esc, or hiding cuts a running transition and leaves no layer behind.
        click(center(tile.rect))
        precondition(transition.isActive)
        card.exitZoom()
        precondition(transition.cancelledCount == cancelled + 1 && transition.isActive && card.zoom == nil,
                     "A new zoom cancels the running transition and starts its own")
        let generation = transition.generation
        await settle(0.12)
        precondition(transition.generation == generation && transition.isActive, "The newer transition is still running")
        await pump(until: { !transition.isActive })
        click(center(tile.rect))
        precondition(transition.isActive)
        overlay.hide()
        precondition(!transition.isActive && transition.layerCount == 0 && card.zoom == nil && card.subviews.isEmpty,
                     "Hiding cancels the transition and removes its layers")
        await settle(0.35)
        precondition(!transition.isActive && transition.layerCount == 0, "A late completion from a cancelled transition is ignored")
        panel.openHoverCard()
        click(center(tile.rect))
        await pressEscape(in: overlay) { card.zoom == nil }
        await pump(until: { !transition.isActive })
        precondition(card.zoom == nil && transition.layerCount == 0 && card.subviews.isEmpty, "Esc after a zoom-in ends cleanly")

        // Reduce Motion skips the animation but not the zoom.
        transition.reduceMotion = { true }
        let quiet = transition.startedCount
        click(center(tile.rect))
        precondition(card.zoom == .account(key) && !transition.isActive && transition.startedCount == quiet
                     && overlay.frame == overviewFrame, "Reduce Motion zooms in at once with no layers")
        card.exitZoom()
        precondition(card.zoom == nil && !transition.isActive && transition.startedCount == quiet, "Reduce Motion zooms out at once")
        transition.reduceMotion = { false }
        // Without a visible window the change happens at once and nothing is captured.
        let loose = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let headless = ZoomTransition(view: loose, cornerRadius: 12)
        var changes = 0
        headless.run(zoomingIn: true, origin: { NSRect(x: 0, y: 0, width: 10, height: 10) }, change: { changes += 1 })
        precondition(changes == 1 && headless.startedCount == 0 && !headless.isActive && loose.subviews.isEmpty,
                     "A view outside a visible window never animates")
        overlay.hide()
        print("PASS the zoom keeps the overlay frame, animates from the clicked tile and back, and cancels cleanly")
        print("PASS click-to-zoom opens account, badge and Spark views, scrubs the chart, and Esc, back, leaving and hiding all return to the overview")
    }


    // MARK: v0.7.4 fixed viewport, scrolled origin, interruption and appearance repairs

    private static func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }

    /// The bitmap a transition layer shows, as the layer holds it.
    private static func layerImage(_ layer: CALayer?) -> NSBitmapImageRep {
        guard let contents = layer?.contents else { preconditionFailure("The transition layer has no snapshot") }
        let rep = NSBitmapImageRep(cgImage: contents as! CGImage)
        rep.size = layer?.bounds.size ?? rep.size
        return rep
    }

    /// Opaque dark ink and opaque near-white pixels in a bitmap; translucent fills are not counted.
    private static func inkCounts(_ image: NSBitmapImageRep) -> (dark: Int, light: Int) {
        var rgba = [Int](repeating: 0, count: 4)
        var dark = 0, light = 0
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                image.getPixel(&rgba, atX: x, y: y)
                guard rgba[3] > 204 else { continue }
                let luma = (0.2126 * Double(rgba[0]) + 0.7152 * Double(rgba[1]) + 0.0722 * Double(rgba[2])) / 255
                if luma < 0.30 { dark += 1 } else if luma > 0.90 { light += 1 }
            }
        }
        return (dark, light)
    }

    /// Waits for `condition` while requiring the panel to hold exactly `frame` (origin and size) on every pass.
    private static func requireStill(_ window: NSWindow, _ frame: NSRect, _ what: String, until condition: () -> Bool) async {
        let end = Date() + 5
        while true {
            precondition(window.frame == frame, "\(what): the panel moved from \(frame) to \(window.frame)")
            if condition() { return }
            precondition(Date() < end, "\(what): timed out")
            pumpAppKit()
            await Task.yield()
        }
    }

    /// A panel that places itself the way the bubble does, on a fake screen of `maxWidth` by `maxHeight` points.
    private static func standaloneOverlay(_ readings: [UsageReading], now: Date, maxWidth: CGFloat = 1000,
                                          maxHeight: CGFloat, show: Bool = true) throws -> HoverCardPanel {
        let overlay = HoverCardPanel()
        let history = UsageHistory(file: nil)
        seedHistory(history, readings.filter { $0.account != "Claude" }, at: now)
        overlay.update(readings, spark: try spark(speed: 40, at: now), sparkSamples: [], history: history)
        overlay.card.now = now
        overlay.card.transition.reduceMotion = { false }
        let origin = NSPoint(x: 200, y: 200)
        func place(_ panel: HoverCardPanel) {
            let frame = NSRect(origin: origin, size: panel.size(maxWidth: maxWidth, maxHeight: maxHeight))
            if panel.frame != frame { panel.setFrame(frame, display: true) }
        }
        overlay.onZoomChange = { [weak overlay] in
            guard let overlay else { return }
            place(overlay)
        }
        place(overlay)
        if show { overlay.show() }
        overlay.contentView?.layoutSubtreeIfNeeded()
        return overlay
    }

    private static func verifyFixedViewportZoom() async throws {
        let now = Date()
        let everyone = usage(at: now)
        func named(_ names: [String]) -> [UsageReading] { everyone.filter { names.contains($0.account ?? $0.label) } }

        // One outer frame for every overview: 1 to 6 tiles, a single banked-resets row, all as wide as the zoom. Zooming
        // in, running, finishing, zooming out and Esc never move or resize the panel, and a zoomed card taller than
        // the viewport scrolls inside it.
        let fixtures: [(String, [UsageReading], Bool)] = [
            ("six tiles", everyone, true), ("one tile", named(["Claude"]), false), ("two tiles", named(["Claude", "Team"]), false),
            ("one banked-resets row", named(["Claude", "Team", "Codex"]), false)]
        var scrolledInside = 0
        for (label, readings, withSpark) in fixtures {
            let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
            defer { panel.stop() }
            panel.update(readings)
            if withSpark { panel.updateSpark(sparkJSON(running: 3, waiting: 2, total: 6, at: now), at: now) }
            panel.place(leftOf: dock)
            var pointer = NSPoint(x: 1800, y: 900)
            panel.pointerLocation = { pointer }
            panel.openHoverCard()
            let overlay = panel.usageOverlay
            let card = overlay.card
            card.now = now
            card.transition.reduceMotion = { false }
            precondition(overlay.isVisible && card.zoom == nil, "\(label): the overview opens")
            let frame = overlay.frame
            precondition(frame.width == 644 && card.frame.width == 644,
                         "\(label): every overview is as wide as the zoom: \(frame.width)/\(card.frame.width)")
            pointer = NSPoint(x: frame.midX, y: frame.midY)
            let targets = card.zoomTargets()
            precondition(!targets.isEmpty, "\(label): has tiles")
            for target in targets where !target.isBadge || target.zoom == targets.first(where: \.isBadge)?.zoom {
                let point = NSPoint(x: target.rect.midX, y: target.rect.midY)
                card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: point))
                precondition(card.zoom == target.zoom && card.frame.width == 644, "\(label): the tile zooms")
                precondition(card.transition.isActive, "\(label): the zoom animates")
                await requireStill(overlay, frame, "\(label) zoom in") { !card.transition.isActive }
                precondition(overlay.frame == frame && card.frame.height >= overlay.frame.height,
                             "\(label): the zoomed card fills the same viewport: \(card.frame) in \(overlay.frame)")
                if card.frame.height > overlay.frame.height {
                    scrolledInside += 1
                    precondition(overlay.scrollView.hasVerticalScroller, "\(label): a taller zoomed card scrolls inside the panel")
                }
                card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: NSPoint(x: card.backRect.midX, y: card.backRect.midY)))
                precondition(card.zoom == nil && card.transition.isActive, "\(label): ← All animates back")
                await requireStill(overlay, frame, "\(label) zoom out") { !card.transition.isActive }
                precondition(card.zoom == nil && card.frame.width == 644 && card.transition.layerCount == 0)
            }
            // Esc, mid-flight and settled, leaves the same frame too.
            let first = targets[0]
            card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: NSPoint(x: first.rect.midX, y: first.rect.midY)))
            await requireStill(overlay, frame, "\(label) Esc zoom in") { !card.transition.isActive }
            await pressEscape(in: overlay) { card.zoom == nil }
            await requireStill(overlay, frame, "\(label) Esc zoom out") { !card.transition.isActive }
            precondition(overlay.frame == frame && card.zoom == nil)
            print("PASS \(label): the outer panel keeps one frame, \(Int(frame.width)) by \(Int(frame.height)), through zoom in, zoom out and Esc")
        }
        precondition(scrolledInside > 0, "At least one fixture zooms to a card taller than its viewport and scrolls inside the panel")

        // A short screen: the overview scrolls, and the zoom keeps the viewport as it is.
        let short = try standaloneOverlay(everyone, now: now, maxHeight: 360)
        defer { short.orderOut(nil) }
        let card = short.card
        let transition = card.transition
        let clip = short.scrollView.contentView
        let viewportSize = clip.bounds.size
        let frame = short.frame
        precondition(viewportSize == frame.size, "The viewport is the panel: \(viewportSize) vs \(frame.size)")
        precondition(frame.height == 360 && frame.width == 644 && short.scrollView.hasVerticalScroller
                     && card.frame.height > 360 + 40, "A tall overview on a short screen scrolls: \(frame) card \(card.frame)")
        let tile = card.zoomTargets().last { !$0.isBadge }!
        let scrollY = min(card.frame.height - viewportSize.height, max(0, tile.rect.minY - 24))
        precondition(scrollY > 40, "The overview scrolls down: \(scrollY)")
        clip.scroll(to: NSPoint(x: 0, y: scrollY))
        short.scrollView.reflectScrolledClipView(clip)
        let saved = clip.bounds.origin
        precondition(saved.y == scrollY && saved.y > 0, "The overview is scrolled: \(saved)")
        let visible = NSRect(origin: .zero, size: viewportSize)
        let expected = tile.rect.offsetBy(dx: 0, dy: -saved.y).intersection(visible)
        precondition(!expected.isNull && !expected.isEmpty && expected.minY != tile.rect.minY,
                     "The clicked tile is visible in the scrolled viewport: \(expected) vs document \(tile.rect)")
        func flipped(_ rect: NSRect) -> CGPoint { CGPoint(x: rect.midX, y: viewportSize.height - rect.midY) }
        func animation(_ layer: CALayer?, _ key: String) -> CABasicAnimation {
            guard let found = layer?.animation(forKey: key) as? CABasicAnimation else { preconditionFailure("Missing \(key) animation") }
            return found
        }
        card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: NSPoint(x: tile.rect.midX, y: tile.rect.midY)))
        precondition(card.zoom == .spark && transition.isActive && transition.layerCount == 2, "The scrolled tile zooms with layers")
        precondition(transition.lastOrigin == expected,
                     "The animation origin is in viewport coordinates, not document ones: \(String(describing: transition.lastOrigin)) vs \(expected)")
        precondition((animation(transition.foreground, "position").fromValue as? NSValue)?.pointValue == flipped(expected),
                     "The card starts at the visible tile's center")
        precondition(transition.foreground?.bounds.size == viewportSize && transition.background?.bounds.size == viewportSize,
                     "Both snapshots cover only the visible viewport")
        precondition(card.subviews.count == 1 && card.subviews[0].frame == NSRect(origin: .zero, size: viewportSize),
                     "The overlay sits over the zoomed viewport: \(card.subviews.map(\.frame))")
        await requireStill(short, frame, "scrolled zoom in") { !transition.isActive }
        precondition(clip.bounds.origin == .zero && card.frame.height > viewportSize.height && short.scrollView.hasVerticalScroller,
                     "The zoomed detail opens at its top and scrolls inside the panel: \(clip.bounds.origin) card \(card.frame)")
        precondition(transition.layerCount == 0 && card.subviews.isEmpty)
        // Scrolling inside the zoomed card moves the content, never the panel.
        clip.scroll(to: NSPoint(x: 0, y: 30))
        short.scrollView.reflectScrolledClipView(clip)
        precondition(short.frame == frame, "Scrolling a zoomed card leaves the panel where it is")
        card.exitZoom()
        precondition(card.zoom == nil && transition.isActive && clip.bounds.origin == saved,
                     "Zooming out restores the overview's scroll offset: \(clip.bounds.origin) vs \(saved)")
        precondition(transition.lastOrigin == expected, "The zoom-out returns to the same visible tile: \(String(describing: transition.lastOrigin))")
        precondition(card.subviews.count == 1 && card.subviews[0].frame == NSRect(origin: saved, size: viewportSize),
                     "The overlay follows the restored viewport: \(card.subviews.map(\.frame)) vs \(saved)")
        precondition((animation(transition.foreground, "position").toValue as? NSValue)?.pointValue == flipped(expected))
        await requireStill(short, frame, "scrolled zoom out") { !transition.isActive }
        precondition(clip.bounds.origin == saved && transition.layerCount == 0 && card.subviews.isEmpty)
        // Scrolling mid-animation cancels the transition so snapshots never drift behind scrolled live content.
        let scrollCancelBefore = transition.cancelledCount
        card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: NSPoint(x: tile.rect.midX, y: tile.rect.midY)))
        precondition(transition.isActive && transition.layerCount == 2)
        clip.scroll(to: NSPoint(x: 0, y: 30))
        short.scrollView.reflectScrolledClipView(clip)
        precondition(!transition.isActive && transition.layerCount == 0 && transition.cancelledCount == scrollCancelBefore + 1
                     && card.subviews.isEmpty,
                     "Scrolling 30pt mid-animation must cancel the transition and reveal live drawing")
        card.exitZoom()
        await pump(until: { !transition.isActive })
        // A viewport that changes size under a running transition cancels it cleanly.
        let cancelled = transition.cancelledCount
        card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: NSPoint(x: tile.rect.midX, y: tile.rect.midY)))
        precondition(transition.isActive)
        short.setFrame(NSRect(origin: frame.origin, size: NSSize(width: frame.width, height: 300)), display: true)
        short.contentView?.layoutSubtreeIfNeeded()
        precondition(!transition.isActive && transition.layerCount == 0 && transition.cancelledCount == cancelled + 1 && card.subviews.isEmpty,
                     "A viewport size change cancels the running transition and removes its layers")
        short.setFrame(frame, display: true)
        short.contentView?.layoutSubtreeIfNeeded()
        card.exitZoom()
        await pump(until: { !transition.isActive })
        precondition(card.zoom == nil && short.frame == frame && transition.layerCount == 0)
        short.hide()
        print("PASS a short screen keeps one viewport, animates from the scrolled tile in viewport coordinates, restores the scroll offset and cancels on scroll or resize")

        // Narrow screen (600pt): zoom keeps the 600pt layout's exact height and animates without shrinking to 474pt.
        let narrow = try standaloneOverlay(everyone, now: now, maxWidth: 600, maxHeight: 1100)
        defer { narrow.orderOut(nil) }
        let narrowCard = narrow.card
        let narrowFrame = narrow.frame
        let startedBefore = narrowCard.transition.startedCount
        precondition(narrowFrame.width == 600 && narrowFrame.height > 550,
                     "A 600pt screen wraps to two columns: \(narrowFrame)")
        let narrowTile = narrowCard.zoomTargets().first { !$0.isBadge }!
        narrowCard.mouseDown(with: mouseEvent(.leftMouseDown, in: narrowCard,
                                              at: NSPoint(x: narrowTile.rect.midX, y: narrowTile.rect.midY)))
        precondition(narrow.frame == narrowFrame && narrowCard.transition.startedCount == startedBefore + 1
                     && narrowCard.transition.isActive,
                     "Narrow-screen zoom keeps its exact frame and animates: \(narrow.frame) vs \(narrowFrame)")
        await requireStill(narrow, narrowFrame, "narrow screen zoom in") { !narrowCard.transition.isActive }
        narrowCard.exitZoom()
        precondition(narrow.frame == narrowFrame && narrowCard.transition.isActive,
                     "Narrow-screen zoom-out keeps its exact frame and animates")
        await requireStill(narrow, narrowFrame, "narrow screen zoom out") { !narrowCard.transition.isActive }
        narrow.orderOut(nil)

        // Callback ownership check uses a never-shown panel so AppKit's current event cannot hold a transient reference.
        weak var leakedOverlay: HoverCardPanel?
        try autoreleasepool {
            let probe = try standaloneOverlay(everyone, now: now, maxWidth: 600, maxHeight: 1100, show: false)
            leakedOverlay = probe
            probe.card.zoomTo(.spark)
            probe.card.exitZoom()
        }
        precondition(leakedOverlay == nil, "standaloneOverlay must not leak through its zoom callback")

        // Badge reversal + live update while zoomed: clicking a 20x20 badge shrinks back into that 20x20 badge, and
        // a live reset-time change while zoomed never shifts the panel height on return.
        let badgePanel = try standaloneOverlay(everyone, now: now, maxHeight: 1100)
        defer { badgePanel.orderOut(nil) }
        let badgeCard = badgePanel.card
        let badgeFrame = badgePanel.frame
        let badgeTarget = badgeCard.zoomTargets().first { $0.isBadge }!
        precondition(badgeTarget.rect.size == NSSize(width: 20, height: 20), "Timeline badge is 20x20: \(badgeTarget.rect)")
        badgeCard.mouseDown(with: mouseEvent(.leftMouseDown, in: badgeCard,
                                             at: NSPoint(x: badgeTarget.rect.midX, y: badgeTarget.rect.midY)))
        precondition(badgeCard.transition.lastOrigin == badgeTarget.rect && badgePanel.frame == badgeFrame)
        await requireStill(badgePanel, badgeFrame, "badge zoom in") { !badgeCard.transition.isActive }
        // While zoomed, shift another account's reset time onto the same hour so the overview gains a second timeline tier.
        let claudeReset = everyone.first { $0.account == "Claude" && $0.isWeekly }!.resetsAt!
        let stacked = everyone.map { reading -> UsageReading in
            guard reading.account == "Team", reading.isWeekly else { return reading }
            return UsageReading(label: reading.label, provider: reading.provider, duration: reading.duration,
                                used: reading.used, resetsAt: claudeReset, observedAt: reading.observedAt,
                                stateIsOK: reading.stateIsOK, hoverOnly: reading.hoverOnly, account: reading.account,
                                isWeekly: reading.isWeekly, bankedResets: reading.bankedResets,
                                isAnthropicFeedAccount: reading.isAnthropicFeedAccount, series: reading.series,
                                telemetry: reading.telemetry)
        }
        badgePanel.update(stacked, spark: try spark(speed: 40, at: now), sparkSamples: [], history: badgeCard.history)
        badgeCard.exitZoom()
        precondition(badgePanel.frame == badgeFrame && badgeCard.transition.isActive,
                     "A live timeline change while zoomed must not resize the panel on return: \(badgePanel.frame) vs \(badgeFrame)")
        precondition(badgeCard.transition.lastOrigin?.size == NSSize(width: 20, height: 20),
                     "Zooming out of a badge returns to the 20x20 badge, not the account tile: \(String(describing: badgeCard.transition.lastOrigin))")
        await requireStill(badgePanel, badgeFrame, "badge + live update zoom out") { !badgeCard.transition.isActive }
        badgePanel.orderOut(nil)

        // Removing a timeline tier while zoomed keeps the overview tall enough for the locked viewport so zoom-out
        // and any subsequent zoom still animate cleanly.
        let shrinkPanel = try standaloneOverlay(stacked, now: now, maxHeight: 1100)
        defer { shrinkPanel.orderOut(nil) }
        let shrinkCard = shrinkPanel.card
        let shrinkFrame = shrinkPanel.frame
        precondition(shrinkFrame.height > badgeFrame.height,
                     "Stacked timeline opens taller than unstacked: \(shrinkFrame) vs \(badgeFrame)")
        let shrinkTile = shrinkCard.zoomTargets().first { !$0.isBadge }!
        shrinkCard.mouseDown(with: mouseEvent(.leftMouseDown, in: shrinkCard,
                                              at: NSPoint(x: shrinkTile.rect.midX, y: shrinkTile.rect.midY)))
        await requireStill(shrinkPanel, shrinkFrame, "shrink-tier zoom in") { !shrinkCard.transition.isActive }
        shrinkPanel.update(everyone, spark: try spark(speed: 40, at: now), sparkSamples: [], history: shrinkCard.history)
        shrinkCard.exitZoom()
        precondition(shrinkPanel.frame == shrinkFrame && shrinkCard.transition.isActive,
                     "Removing a timeline tier while zoomed must still animate zoom-out: \(shrinkPanel.frame) vs \(shrinkFrame)")
        await requireStill(shrinkPanel, shrinkFrame, "shrink-tier zoom out") { !shrinkCard.transition.isActive }
        shrinkCard.mouseDown(with: mouseEvent(.leftMouseDown, in: shrinkCard,
                                              at: NSPoint(x: shrinkTile.rect.midX, y: shrinkTile.rect.midY)))
        precondition(shrinkPanel.frame == shrinkFrame && shrinkCard.transition.isActive,
                     "A subsequent zoom after removing a timeline tier must still animate")
        await requireStill(shrinkPanel, shrinkFrame, "shrink-tier second zoom in") { !shrinkCard.transition.isActive }
        shrinkPanel.orderOut(nil)

        // Legacy scrollbar preference never steals 17pt from a single-account viewport when zooming into a scrollable card.
        let legacyPanel = try standaloneOverlay(named(["Claude"]), now: now, maxHeight: 1100)
        defer { legacyPanel.orderOut(nil) }
        legacyPanel.scrollView.scrollerStyle = .legacy
        legacyPanel.contentView?.layoutSubtreeIfNeeded()
        let legacyCard = legacyPanel.card
        let legacyFrame = legacyPanel.frame
        let legacyClip = legacyPanel.scrollView.contentView
        precondition(legacyClip.bounds.width == 644 && legacyPanel.scrollView.scrollerStyle == .overlay,
                     "Overlay scroll view keeps overlay scrollers and full 644pt viewport width")
        let legacyTile = legacyCard.zoomTargets().first { !$0.isBadge }!
        legacyCard.mouseDown(with: mouseEvent(.leftMouseDown, in: legacyCard,
                                              at: NSPoint(x: legacyTile.rect.midX, y: legacyTile.rect.midY)))
        precondition(legacyPanel.frame == legacyFrame && legacyClip.bounds.width == 644 && legacyCard.transition.isActive,
                     "Single-account zoom keeps 644pt viewport width and animates even with legacy scroller requests")
        await requireStill(legacyPanel, legacyFrame, "legacy scroller zoom in") { !legacyCard.transition.isActive }
        legacyCard.exitZoom()
        precondition(legacyPanel.frame == legacyFrame && legacyClip.bounds.width == 644 && legacyCard.transition.isActive,
                     "Single-account zoom-out keeps 644pt viewport width and animates")
        await requireStill(legacyPanel, legacyFrame, "legacy scroller zoom out") { !legacyCard.transition.isActive }
        legacyPanel.orderOut(nil)
        print("PASS narrow 600pt screen, badge reversal, live tier add/remove while zoomed, legacy scroller stability, and teardown all pass")

        // Interruption: Esc mid zoom-in and a click mid zoom-out both continue from the layers' live state.
        let big = try standaloneOverlay(everyone, now: now, maxHeight: 1100)
        defer { big.orderOut(nil) }
        let bigCard = big.card
        let live = bigCard.transition
        let bigFrame = big.frame
        let bigTile = bigCard.zoomTargets().first { !$0.isBadge }!
        let bigPoint = NSPoint(x: bigTile.rect.midX, y: bigTile.rect.midY)
        let startScale = Double(bigTile.rect.width / bigCard.bounds.width)
        var interrupted = false
        for wait in [0.04, 0.03, 0.05, 0.02, 0.06, 0.04] where !interrupted {
            bigCard.mouseDown(with: mouseEvent(.leftMouseDown, in: bigCard, at: bigPoint))
            await settle(wait)
            if live.isActive, let present = live.foreground?.presentation(), present.opacity < 0.9, present.opacity > 0.36 {
                await pressEscape(in: big) { bigCard.zoom == nil }
                interrupted = true
            } else {
                bigCard.exitZoom()
                await pump(until: { !live.isActive })
            }
        }
        precondition(interrupted, "A zoom-in was caught mid-flight to interrupt")
        guard let caught = live.lastInterruption else { preconditionFailure("Esc mid zoom-in must start from the live state") }
        precondition(live.isActive && bigCard.zoom == nil, "Esc starts the reverse animation at once")
        precondition(Double(caught.scaleX) > startScale && Double(caught.scaleX) < 0.999 && caught.opacity < 0.999 && caught.opacity > 0.35
                     && caught.cornerRadius > 0 && caught.cornerRadius < 10,
                     "The live state is between the tile and the full card, not snapped to either end: \(caught)")
        let homeX = live.foreground.map { Double($0.bounds.width / 2) } ?? 0
        precondition(abs(Double(caught.position.x) - homeX) > 0.01 || abs(Double(caught.position.y) - Double(live.foreground!.bounds.height / 2)) > 0.01,
                     "The live position is not the card's final position: \(caught.position)")
        precondition(abs(number(animation(live.foreground, "transform.scale.x").fromValue) - Double(caught.scaleX)) < 1e-6
                     && abs(number(animation(live.foreground, "transform.scale.y").fromValue) - Double(caught.scaleY)) < 1e-6
                     && abs(number(animation(live.foreground, "opacity").fromValue) - Double(caught.opacity)) < 1e-6
                     && abs(number(animation(live.foreground, "cornerRadius").fromValue) - Double(caught.cornerRadius)) < 1e-6
                     && (animation(live.foreground, "position").fromValue as? NSValue)?.pointValue == caught.position
                     && abs(number(animation(live.background, "opacity").fromValue) - Double(caught.backgroundOpacity)) < 1e-6,
                     "The reverse animation starts from the live scale, opacity, corners and position, not scale 1 and opacity 1")
        precondition(number(animation(live.foreground, "transform.scale.x").fromValue) < 0.999
                     && number(animation(live.foreground, "opacity").fromValue) < 0.999)
        await requireStill(big, bigFrame, "interrupted zoom") { !live.isActive }
        precondition(live.layerCount == 0 && bigCard.subviews.isEmpty && bigCard.zoom == nil, "The interrupted transition cleans up every layer")
        // And the other way: a click while the card is still shrinking grows it again from where it is.
        bigCard.mouseDown(with: mouseEvent(.leftMouseDown, in: bigCard, at: bigPoint))
        await pump(until: { !live.isActive })
        var reversed = false
        for wait in [0.04, 0.03, 0.05, 0.02, 0.06] where !reversed {
            bigCard.exitZoom()
            await settle(wait)
            if live.isActive, let present = live.foreground?.presentation(), present.opacity < 0.9, present.opacity > 0.05 {
                bigCard.mouseDown(with: mouseEvent(.leftMouseDown, in: bigCard, at: bigPoint))
                reversed = true
            } else {
                await pump(until: { !live.isActive })
                bigCard.mouseDown(with: mouseEvent(.leftMouseDown, in: bigCard, at: bigPoint))
                await pump(until: { !live.isActive })
            }
        }
        precondition(reversed, "A zoom-out was caught mid-flight to interrupt")
        guard let shrinking = live.lastInterruption else { preconditionFailure("A click mid zoom-out must start from the live state") }
        precondition(bigCard.zoom != nil && shrinking.opacity > 0.01 && shrinking.opacity < 0.999 && live.isActive
                     && abs(number(animation(live.foreground, "opacity").fromValue) - Double(shrinking.opacity)) < 1e-6
                     && abs(number(animation(live.foreground, "transform.scale.x").fromValue) - Double(shrinking.scaleX)) < 1e-6,
                     "The zoom-in continues from the shrinking card's live state: \(shrinking)")
        await requireStill(big, bigFrame, "re-zoom") { !live.isActive }
        precondition(live.layerCount == 0 && bigCard.subviews.isEmpty && bigCard.zoom != nil)
        bigCard.exitZoom()
        await pump(until: { !live.isActive })
        precondition(live.layerCount == 0 && bigCard.zoom == nil && bigCard.subviews.isEmpty)
        print("PASS Esc mid zoom-in and a click mid zoom-out continue from the live layer state and leave no layer behind")

        // The transition snapshots follow the view's own appearance: dark ink on light, light ink on dark, and the same
        // pixels the settled view draws under that appearance.
        func close(_ left: Int, _ right: Int) -> Bool { abs(left - right) <= max(40, Int(0.15 * Double(max(left, right)))) }
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let name = NSAppearance(named: dark ? .darkAqua : .aqua)
            big.appearance = name
            bigCard.appearance = name
            bigCard.update(everyone, spark: try spark(speed: 40, at: now), sparkSamples: [])
            await settle(0.05)
            let scale = Int(big.backingScaleFactor.rounded())
            let overviewReference = render(bigCard, scale: scale, background: false)
            var zoomReference: NSBitmapImageRep?
            let palette = DocksidePalette(dark: dark)
            for zoomingIn in [true, false] {
                if zoomingIn { bigCard.mouseDown(with: mouseEvent(.leftMouseDown, in: bigCard, at: bigPoint)) } else { bigCard.exitZoom() }
                precondition(live.isActive && live.layerCount == 2, "\(mode): the transition runs")
                let card = layerImage(live.foreground), overview = layerImage(live.background)
                precondition(card.pixelsWide == overviewReference.pixelsWide && overview.pixelsWide == overviewReference.pixelsWide,
                             "\(mode): the snapshots are the view's size at the window's scale")
                let overviewInk = inkCounts(overview), cardInk = inkCounts(card)
                for (side, image, ink) in [("card", card, cardInk), ("overview", overview, overviewInk)] {
                    precondition(hasColor(palette.primary, in: image), "\(mode) \(side) snapshot draws its text in the \(mode) primary color")
                    precondition(dark ? ink.light > ink.dark : ink.dark > ink.light,
                                 "\(mode) \(side) snapshot has \(dark ? "light" : "dark") ink, not the other mode's: \(ink)")
                    try save(image, name: "transition-\(mode)-\(zoomingIn ? "in" : "out")-\(side)")
                }
                let overviewReferenceInk = inkCounts(overviewReference)
                precondition(close(overviewInk.dark, overviewReferenceInk.dark) && close(overviewInk.light, overviewReferenceInk.light),
                             "\(mode) overview snapshot matches the settled overview: \(overviewInk) vs \(overviewReferenceInk)")
                if let zoomReference {
                    let referenceInk = inkCounts(zoomReference)
                    precondition(close(cardInk.dark, referenceInk.dark) && close(cardInk.light, referenceInk.light),
                                 "\(mode) card snapshot matches the settled zoom: \(cardInk) vs \(referenceInk)")
                }
                await pump(until: { !live.isActive })
                precondition(live.layerCount == 0 && bigCard.subviews.isEmpty && live.foreground == nil && live.background == nil,
                             "\(mode): no layer stays after the transition")
                if zoomingIn {
                    let reference = render(bigCard, scale: scale, background: false)
                    let referenceInk = inkCounts(reference)
                    precondition(close(cardInk.dark, referenceInk.dark) && close(cardInk.light, referenceInk.light),
                                 "\(mode) card snapshot matches the settled zoom: \(cardInk) vs \(referenceInk)")
                    zoomReference = reference
                }
            }
        }
        big.appearance = nil
        bigCard.appearance = nil
        print("PASS the live transition snapshots keep light-mode dark ink and dark-mode light ink, with no stuck layers")
    }

    // MARK: v0.7.3 adversarial repairs

    private static func hostileSpark(at date: Date) -> SparkStatus {
        let time = UsageDate.format(date)
        return status("""
            {"reachable":true,"models":["sample-model-flash-1017"],"tps":1e20,"tps_at":"\(time)","checked_at":"\(time)",
             "running":9223372036854775807,"waiting":9223372036854775807,"lanes_total":1e20,"lanes_ours":-3}
            """)
    }

    private static func bubbleWords(_ panel: BubblePanel) -> String {
        let bubble = descendants(panel.contentView!).compactMap { $0 as? BubbleView }.first
        return bubble?.accessibilityValue() as? String ?? ""
    }

    private static func verifyV073Repairs() async throws {
        let now = Date()
        let away = NSPoint(x: 1800, y: 900)

        // Findings 1 and 3: out-of-range telemetry is dropped at decode, never reaches the cache, and can never trap a draw.
        let hostile = """
            {"used":42,"tokens":-5,"machines":{"a":{"tokens":1,"share":1e308,"percent":1e308},
              "b":{"tokens":9223372036854775807,"share":0.4,"percent":40},"c":{"tokens":2,"share":2,"percent":200},
              "d":{"tokens":3,"share":-1}},
             "history":[{"used":1e20,"tokens":1},{"used":100.1,"tokens":2},{"used":-4,"tokens":3},{"used":105.5,"tokens":4},
                        {"used":50,"tokens":5}]}
            """
        let decoded = try JSONDecoder().decode(MachineWindow.self, from: Data(hostile.utf8))
        precondition(decoded.history.map(\.used) == [100, 50], "Past windows keep 0...105 clamped to 100: \(decoded.history.map(\.used))")
        precondition(decoded.machines.map(\.name) == ["b"] && decoded.tokens == 0,
                     "Out-of-range shares and negative tokens are dropped: \(decoded.machines.map(\.name)) \(decoded.tokens)")
        let guardJSON = #"{"allowed":true,"reserve":-1,"hours_left":1e308,"sweep_hours":2,"five_hour_max":1e20}"#
        let guardInfo = try JSONDecoder().decode(DrawGuard.self, from: Data(guardJSON.utf8))
        precondition(guardInfo.reserve == nil && guardInfo.hoursLeft == nil && guardInfo.fiveHourMax == nil && guardInfo.sweepHours == 2)
        _ = try JSONEncoder().encode(decoded)

        let extreme = AccountTelemetry(
            verdict: "back_off", reason: "extreme", headroomRatio: 1e300, source: "fixture", ageSeconds: Int.max,
            observedAt: now,
            machineUsage: MachineUsage(
                sevenDay: MachineWindow(used: 1e20, tokens: Int.max,
                                        machines: [MachineShare(name: "x", tokens: Int.max, share: 1e308, percent: 1e308),
                                                   MachineShare(name: "y", tokens: 42, share: 0.5, percent: nil)],
                                        history: [PastWindow(startsAt: now, resetsAt: now, used: 1e20, tokens: Int.max),
                                                  PastWindow(startsAt: nil, resetsAt: nil, used: -1e20, tokens: -1)]),
                fiveHour: nil),
            drawGuard: DrawGuard(allowed: true, sweep: true, sweepHours: 1e308, reserve: 1e308, hoursLeft: 1e308,
                                 fiveHourMax: 1e308))
        let wild = hostileSpark(at: now)
        precondition(wild.tps == nil && wild.running == 100_000 && wild.waiting == 100_000 && wild.lanesTotal == 100_000
                     && wild.lanesOurs == 0, "Spark counts clamp and an absurd speed is dropped")
        let wildLanes = SparkLanes(wild, setting: 0, running: Int.max)
        precondition(wildLanes.extraWaiting == 100_000 + 99_984 && wildLanes.lit == 16, "Lane math never overflows: \(wildLanes)")
        precondition(status(#"{"reachable":true,"tps":-1,"running":-9,"waiting":2.6e0}"#).tps == nil)
        let fast = sparkJSON(running: 2, waiting: 3, total: 6, tps: 1_000_000, at: now)
        precondition(fast.tps == 1_000_000)

        let icon: NSImage? = nil
        for dark in [true, false] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            let palette = DocksidePalette(dark: dark)
            let cell = NSRect(x: 0, y: 0, width: 90, height: 50)
            _ = drawImage(size: cell.size, scale: 2, appearance: appearance) { _ in
                SparkDrawing.normal(wild, in: cell, scale: 1, theme: .glass, palette: palette, icon: icon, at: now)
                SparkDrawing.compact(wild, in: cell, scale: 1, palette: palette, icon: icon)
                SparkDrawing.pinched(wild, center: NSPoint(x: 20, y: 25), height: 50, palette: palette)
                SparkDrawing.micro(wild, center: NSPoint(x: 20, y: 10), palette: palette)
            }
        }
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        panel.pointerLocation = { away }
        panel.update(usage(at: now, telemetry: extreme))
        panel.place(leftOf: dock)
        panel.updateSpark(wild, at: now)
        panel.updateSpark(fast, at: now)
        panel.openHoverCard()
        let overlay = panel.usageOverlay
        let card = overlay.card
        card.now = now + 10
        let key = card.groups.first { $0.telemetry != nil }!.key
        let extremeGroup = card.groups.first { $0.key == key }!
        precondition(!card.accountFooterText(extremeGroup, now: now + 10).isEmpty)
        card.zoomTo(.account(key))
        for dark in [true, false] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let image = render(card)
            try save(image, name: "zoom-account-extreme-" + (dark ? "dark" : "light"))
        }
        card.now = now
        card.zoomTo(.spark)
        for dark in [true, false] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            _ = render(card)
        }
        card.exitZoom()
        print("PASS extreme past windows, shares, counts and speeds decode safely, never trap a draw and encode for the cache")

        // Finding 10 and 4: the cached age keeps counting, and a source with an age keeps both for the footer.
        let aging = AccountTelemetry(source: "fixture", ageSeconds: 100, observedAt: now)
        precondition(aging.hasDetail && aging.age(at: now) == 100 && aging.age(at: now + 90) == 190 && aging.age(at: now - 50) == 100,
                     "The age advances with time since receipt and never goes backward")
        let agedReadings = usage(at: now, telemetry: aging)
        panel.update(agedReadings)
        let agedGroup = card.groups.first { $0.telemetry != nil }!
        let first = card.accountFooterText(agedGroup, now: now)
        let later = card.accountFooterText(agedGroup, now: now + 300)
        precondition(first.contains("fixture") && first != later && later.contains("fixture"),
                     "The zoomed footer ages with the clock and keeps its source: \(first) -> \(later)")
        print("PASS the cached age advances and the zoomed footer keeps its source and a live age")

        // Finding 5: the queue never lies about how many sessions the boxes and the "+N more" label cover.
        for queued in 1...80 {
            for startX in stride(from: 60.0, through: 200.0, by: 7.0) {
                let right = UsageOverlayView.padding + UsageOverlayView.zoomLeft
                let layout = UsageOverlayView.queueLayout(queued: queued, startX: CGFloat(startX), rightEdge: right)
                precondition(layout.shown + layout.remaining == queued && layout.shown <= UsageOverlayView.queueBoxLimit,
                             "Queue \(queued) at \(startX): \(layout)")
                let end = CGFloat(startX) + CGFloat(layout.shown) * (UsageOverlayView.queueBoxWidth + UsageOverlayView.queueBoxGap)
                    - UsageOverlayView.queueBoxGap
                if layout.shown > 0 { precondition(end <= right, "Boxes stay inside the column: \(layout) \(startX)") }
            }
        }
        panel.updateSpark(sparkJSON(running: 2, waiting: 12, total: 6, at: now), at: now)
        card.zoomTo(.spark)
        card.now = now
        for dark in [true, false] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let image = render(card)
            try save(image, name: "zoom-spark-queue-12-" + (dark ? "dark" : "light"))
            guard let drawn = card.drawnQueue else { preconditionFailure("The 12-deep queue must draw") }
            precondition(drawn.shown + drawn.remaining == 12 && drawn.remaining > 0 && drawn.shown > 0,
                         "12 queued sessions: \(drawn.shown) boxes + \(drawn.remaining) more must equal 12")
        }
        print("PASS the Spark queue draws N boxes and +M more with N + M equal to the sessions waiting")

        // Finding 6: a stale Spark counts as offline and clears busy lanes and the queue on the bubble, overview and zoom.
        let fresh = sparkJSON(running: 3, waiting: 5, total: 6, at: now)
        let stale = sparkJSON(running: 3, waiting: 5, total: 6, at: now - 400)
        precondition(!stale.normalized(at: now).reachable, "A stale Spark normalizes to offline")
        let freshLanes = SparkLanes(fresh.normalized(at: now), setting: 0)
        let staleLanes = SparkLanes(stale.normalized(at: now), setting: 0)
        precondition(freshLanes.lit == 3 && freshLanes.extraWaiting == 5 && staleLanes.lit == 0 && staleLanes.extraWaiting == 0)
        let activeNoSpeed = status("""
            {"reachable":true,"models":["sample-model-flash-1017"],"tps":null,"checked_at":"\(UsageDate.format(now))",
             "running":2,"waiting":0,"lanes_total":6,"lanes_ours":3}
            """)
        precondition(!card.isLive(activeNoSpeed, at: now), "An active Spark without a current speed is not live")
        panel.updateSpark(fresh, at: now)
        precondition(bubbleWords(panel).contains("5 waiting"), "A fresh Spark shows its queue on the bubble: \(bubbleWords(panel))")
        precondition((card.accessibilityValue() as? String ?? "").contains("5 waiting"))
        panel.updateSpark(stale, at: now)
        precondition(!bubbleWords(panel).contains("waiting"), "A stale Spark hides the +N queue on the bubble: \(bubbleWords(panel))")
        let overviewWords = card.accessibilityValue() as? String ?? ""
        precondition(!overviewWords.contains("5 waiting") && !overviewWords.contains("3 busy"),
                     "A stale Spark clears the overview card: \(overviewWords)")
        card.zoomTo(.spark)
        card.now = now
        let chart = card.zoomChart(.spark)
        let laneRegion = NSRect(x: UsageOverlayView.padding, y: chart.maxY + 38, width: UsageOverlayView.zoomLeft, height: 140)
        for dark in [true, false] {
            let palette = DocksidePalette(dark: dark)
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            precondition(card.sparkStateText(stale, at: now) == "stale" && card.sparkStateText(fresh, at: now).contains("busy"))
            let staleImage = render(card)
            try save(staleImage, name: "zoom-spark-stale-" + (dark ? "dark" : "light"))
            precondition(!hasColor(palette.spark, in: staleImage, region: laneRegion),
                         "A stale Spark zoom draws no busy lanes and no queue (dark=\(dark))")
            precondition(card.drawnQueue == nil, "A stale Spark zoom draws no queue boxes")
        }
        panel.updateSpark(fresh, at: now)
        card.appearance = NSAppearance(named: .darkAqua)
        precondition(hasColor(DocksidePalette(dark: true).spark, in: render(card), region: laneRegion),
                     "A fresh Spark zoom draws busy lanes")
        card.exitZoom()
        // A reading whose 60-second live speed is about to expire drops Live without a poll, and still arms offline expiry.
        let speedNow = Date()
        let expiringSpeed = status("""
            {"reachable":true,"models":["sample-model-flash-1017"],"tps":38.4,
             "tps_at":"\(UsageDate.format(speedNow - 59))","checked_at":"\(UsageDate.format(speedNow))",
             "running":2,"waiting":0,"lanes_total":6,"lanes_ours":3}
            """)
        precondition(card.isLive(expiringSpeed, at: speedNow), "A 59-second speed reading starts live")
        panel.updateSpark(expiringSpeed, at: speedNow)
        card.now = nil
        await settle(1.8)
        precondition(!card.isLive(expiringSpeed, at: Date()), "Past 60 s the speed reading is no longer live")
        // Scrubbing an empty point on an active Spark says "No speed reading", not "No running sessions".
        panel.updateSpark(activeNoSpeed, at: now)
        card.zoomTo(.spark)
        card.now = now
        let emptyScrub = card.scrubLines(at: NSPoint(x: chart.minX + 34, y: chart.midY))
        precondition(emptyScrub.contains("No speed reading") && !emptyScrub.contains("No running sessions"),
                     "Scrubbing an empty active point says No speed reading: \(emptyScrub)")
        card.exitZoom()
        // A reading that is about to go stale clears by itself, with no new poll.
        let aboutToExpire = sparkJSON(running: 3, waiting: 4, total: 6, at: Date() - 178)
        panel.updateSpark(aboutToExpire, at: Date())
        precondition(bubbleWords(panel).contains("4 waiting"), "A reading inside its freshness window still shows: \(bubbleWords(panel))")
        await settle(3.2)
        precondition(!bubbleWords(panel).contains("waiting"), "The stale timer clears the queue without a poll: \(bubbleWords(panel))")
        print("PASS a stale Spark clears busy lanes and the queue on the bubble, overview and zoom, and clears itself on a timer")

        // Finding 9: the compact Spark cell carries a +N badge clear of the bolt and the speed.
        for dark in [true, false] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            let palette = DocksidePalette(dark: dark)
            let cell = NSRect(x: 0, y: 0, width: 46, height: 50)
            func compact(_ status: SparkStatus, lanes: Int = 0) -> NSBitmapImageRep {
                drawImage(size: cell.size, scale: 4, appearance: appearance) { _ in
                    SparkDrawing.compact(status, lanes: lanes, in: cell, scale: 1, palette: palette, icon: icon)
                }
            }
            let badgeRegion = NSRect(x: 16, y: 0, width: 30, height: 18)
            let withQueue = compact(sparkJSON(running: 2, waiting: 3, total: 6, at: now))
            precondition(hasColor(palette.spark, in: withQueue, region: badgeRegion)
                         && hasColor(SparkDrawing.pillInk(palette), in: withQueue, region: badgeRegion, tolerance: 0.05),
                         "Compact Spark draws a +N badge when sessions wait (dark=\(dark))")
            precondition(!hasColor(palette.spark, in: compact(sparkJSON(running: 2, waiting: 0, total: 6, at: now)), region: badgeRegion),
                         "Compact Spark draws no badge with an empty queue (dark=\(dark))")
            precondition(hasColor(palette.spark, in: compact(sparkJSON(running: 5, waiting: 0, total: 6, at: now), lanes: 2), region: badgeRegion),
                         "Compact Spark badge counts busy sessions past the last lane (dark=\(dark))")
            precondition(SparkDrawing.fitWaitingPill(100_000, maxWidth: cell.width - 18, height: 11, fontSize: 8)?.label == "99+",
                         "Compact Spark pill falls back to exact 99+ text for oversized queues")
            precondition(hasColor(palette.spark, in: compact(sparkJSON(running: 2, waiting: 100_000, total: 6, at: now)), region: badgeRegion),
                         "Compact Spark badge falls back to 99+ for oversized queues instead of disappearing (dark=\(dark))")
            precondition(!hasColor(palette.spark, in: compact(stale.normalized(at: now)), region: badgeRegion),
                         "Compact Spark badge hides for a stale reading (dark=\(dark))")
        }
        print("PASS the compact Spark cell shows a +N badge for waiting and rolled-up sessions")
    }

    private static func verifyStatsRepairs(_ stats: SystemStatsView, overlay: StatsHoverPanel) async throws {
        let card = overlay.card
        card.transition.reduceMotion = { false }
        let base = Date().addingTimeInterval(600)
        func reading(_ step: Int, cpu: Double? = 55, gpu: Double? = 40, memory: Double? = 60, temperature: Double? = 58)
            -> SystemStatsReading {
            SystemStatsReading(cpuPercent: cpu, gpuPercent: gpu, memoryPercent: memory, temperatureCelsius: temperature,
                               topGPUApp: ("Sample App", 23), swapUsedBytes: 2_147_483_648, sampledAt: base + Double(step) * 2)
        }
        func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }
        func click(_ point: NSPoint) { card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: point)) }
        stats.pointerLocation = { NSEvent.mouseLocation }
        for step in 0..<20 { stats.update(reading(step)) }
        stats.beginHover()
        await pump(until: { overlay.isVisible })
        let metrics = card.tiles.map(\.metric)
        func tileRect(_ metric: SystemStatsView.Metric) -> NSRect { card.tileRect(at: metrics.firstIndex(of: metric)!) }

        // Finding 12: a stats refresh never tears the Esc monitors down and rebuilds them.
        click(center(tileRect(.cpu)))
        precondition(card.zoom == .cpu && overlay.isWatchingEscape)
        let installs = overlay.escapeInstallCount
        for step in 20..<26 { stats.update(reading(step)) }
        precondition(overlay.isWatchingEscape && overlay.escapeInstallCount == installs,
                     "Refreshing stats must not reinstall the Esc monitors: \(installs) -> \(overlay.escapeInstallCount)")
        card.exitZoom()
        precondition(!overlay.isWatchingEscape)

        // Finding 11: the footer names the real 2-second poll, and the axis names its end points.
        precondition(StatsOverlayView.samplingNote == "One reading every 2 s")
        for (unit, low, high) in [(TemperatureUnit.celsius, "25°C", "120°C"), (.fahrenheit, "77°F", "248°F")] {
            stats.setTemperatureUnit(unit)
            stats.update(reading(26))
            let tile = card.tiles.first { $0.metric == .temperature }!
            precondition(tile.axis(tile.range.lowerBound) == low && tile.axis(tile.range.upperBound) == high,
                         "The temperature axis reads \(low) to \(high), saw \(tile.axis(tile.range.lowerBound)) to \(tile.axis(tile.range.upperBound))")
        }
        // Every tile zooms inside the same panel frame, with the chart filling the stationary height.
        let overviewFrame = overlay.frame
        precondition(overviewFrame.width == 520 && overviewFrame.height >= 322, "\(overviewFrame)")
        let transition = card.transition
        stats.pointerLocation = { NSPoint(x: overlay.frame.midX, y: overlay.frame.midY) }
        for metric in metrics {
            let rect = tileRect(metric)
            let startedBefore = transition.startedCount
            click(center(rect))
            precondition(card.zoom == metric && overlay.frame == overviewFrame,
                         "\(metric) zoom keeps the panel frame: \(overlay.frame) vs \(overviewFrame)")
            precondition(transition.isActive && transition.startedCount == startedBefore + 1 && transition.lastOrigin == rect,
                         "\(metric) zoom grows from its tile: active \(transition.isActive) started \(transition.startedCount)/\(startedBefore) origin \(String(describing: transition.lastOrigin)) vs \(rect)")
            precondition(transition.layerCount == 2, "\(metric) zoom runs two overlay layers")
            let chart = card.chartRect
            precondition(chart.height >= 188 && chart.maxY + 8 + 44 <= card.bounds.height - 30,
                         "\(metric) chart and summary strip fit above the footer: \(chart) in \(card.bounds)")
            for y in [chart.minY + 1, chart.maxY - 1] {
                precondition(!card.scrubLines(at: NSPoint(x: chart.maxX - 30, y: y)).isEmpty,
                             "\(metric) scrub tracks the full chart height (y=\(y))")
            }
            await pump(until: { !transition.isActive })
            card.exitZoom()
            precondition(card.zoom == nil && overlay.frame == overviewFrame && transition.lastOrigin == rect,
                         "\(metric) unzoom returns to its tile with the same panel frame")
            await pump(until: { !transition.isActive })
            precondition(transition.layerCount == 0)
        }
        stats.pointerLocation = { NSEvent.mouseLocation }
        // GPU and Temperature zoom render cleanly in both appearances.
        for metric in [SystemStatsView.Metric.gpu, .temperature] {
            click(center(tileRect(metric)))
            precondition(card.zoom == metric && overlay.frame == overviewFrame)
            for dark in [true, false] {
                restyleStats(dark: dark, stats, overlay)
                let image = render(card)
                try save(image, name: "zoom-\(metric == .gpu ? "gpu" : "temperature")-" + (dark ? "dark" : "light"))
                if metric == .temperature {
                    // The thermal band legitimately runs to red; the curve must still draw in its own band color.
                    precondition(hasColor(DocksidePalette(dark: dark).thermal(58), in: image),
                                 "Temperature zoom draws the thermal curve (dark=\(dark))")
                } else {
                    precondition(firstRedPixel(image, minimumChroma: 60) == nil, "\(metric) zoom has no red (dark=\(dark))")
                    precondition(hasColor(DocksidePalette(dark: dark).gpu, in: image),
                                 "The GPU zoom draws its curve in the \(dark ? "dark" : "light") palette's GPU color")
                }
            }
            card.exitZoom()
        }
        print("PASS the stats zoom names its 2-second poll, labels 25°C to 120°C and 77°F to 248°F, and GPU and Temperature zoom render cleanly")

        // Finding 7: a reading that is missing now shows a dash, never 0%, 25°C or an all-free memory bar.
        stats.setTemperatureUnit(.celsius)
        stats.update(SystemStatsReading(topGPUApp: nil, swapUsedBytes: nil, sampledAt: base + 60))
        for metric in metrics {
            let tile = card.tiles.first { $0.metric == metric }!
            let cells = card.summaryCells(tile)
            precondition(tile.liveValue == nil && cells[0].0 == "Live" && cells[0].1 == "—",
                         "\(metric) must show a dash for Live, saw \(cells)")
            precondition(cells[1].1 != "—" && cells[3].1 != "—", "Peak and Min still come from valid samples: \(cells)")
        }
        precondition(card.detail.memory == nil, "A failed memory sample must leave the RAM split unavailable")
        for metric in metrics {
            click(center(tileRect(metric)))
            for dark in [true, false] {
                restyleStats(dark: dark, stats, overlay) { SystemStatsReading(topGPUApp: nil, swapUsedBytes: nil, sampledAt: $0) }
                let image = render(card)
                precondition(metric == .temperature || firstRedPixel(image, minimumChroma: 60) == nil,
                             "\(metric) zoom with a missing reading has no red (dark=\(dark))")
            }
            card.exitZoom()
        }
        stats.update(reading(40))
        let live = card.tiles.first { $0.metric == .cpu }!
        precondition(card.summaryCells(live)[0].1 == "55%", "A present reading shows its value: \(card.summaryCells(live))")
        precondition(card.detail.memory.map { $0.free == $0.physical } != true && card.detail.memory != nil)
        print("PASS unavailable CPU, GPU, RAM and Temperature readings show a dash instead of 0%, 25°C or all-free memory")

        // Finding 12: quitting orders out the right strip and its overlay, Esc monitor and timers.
        click(center(tileRect(.cpu)))
        precondition(card.zoom == .cpu && overlay.isWatchingEscape && overlay.isVisible)
        stats.visibilityChanged(reset: true)
        precondition(!overlay.isVisible && !overlay.isWatchingEscape && card.zoom == nil,
                     "Ordering the strip out must close the stats overlay and its Esc monitor")
        let strip = DockStripPanel()
        strip.stop()
        precondition(!strip.isVisible)
        print("PASS quitting orders out the stats strip, its overlay and its Esc monitor")
    }

    // MARK: Round 2 regressions

    /// Rows (in points) holding pixels that differ from the region's top left corner.
    private static func inkRows(_ image: NSBitmapImageRep, _ region: NSRect) -> [CGFloat] {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let x = pixelRange(region.minX, region.maxX, scale: scale, limit: image.pixelsWide)
        let y = pixelRange(region.minY, region.maxY, scale: scale, limit: image.pixelsHigh)
        guard let top = y.first, let left = x.first else { return [] }
        var background = [Int](repeating: 0, count: 4)
        image.getPixel(&background, atX: left, y: top)
        var rgba = [Int](repeating: 0, count: 4)
        return y.filter { row in
            x.contains { column in
                image.getPixel(&rgba, atX: column, y: row)
                return zip(rgba, background).contains { abs($0 - $1) > 40 }
            }
        }.map { CGFloat($0) / scale }
    }

    private static func verifyRound2() throws {
        let now = Date()
        let panel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { panel.stop() }
        let card = panel.usageOverlay.card
        card.now = now
        let pad = UsageOverlayView.padding
        let chartLeft = pad + 10, chartWidth = 476 - 2 * pad - 20
        func chartX(_ fraction: Double) -> CGFloat { chartLeft + CGFloat(fraction) * chartWidth }
        let header = UsageOverlayView.headerHeight(width: 476)
        func chartY(_ share: Double) -> CGFloat { header + 9 + 36 + 5 + 60 - CGFloat(share) * 60 }

        // 1. A chart marker at 100% never touches the subtitle, in either appearance.
        panel.update([reading("Sample", .codex, hours: 168, used: 100, remaining: 100, weekly: true, now: now)])
        card.frame.size = card.fit(maxWidth: 476)
        for dark in [false, true] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let image = render(card)
            let dotX = chartX(1 - 100 / 168.0)
            let fill = card.docksidePalette.provider(.codex)
            let text = inkRows(image, NSRect(x: 24, y: header + 27, width: dotX - 10 - 24, height: 24))
            let dotTop = stride(from: header + 40, to: header + 56, by: 0.5).first {
                hasColor(fill, in: image, region: NSRect(x: dotX - 1.5, y: $0, width: 3, height: 0.5))
            }
            guard let textBottom = text.last, let dotTop else { preconditionFailure("Subtitle or marker missing") }
            precondition(dotTop - textBottom >= 2, "The 100% marker overlaps the subtitle (dark=\(dark)): \(textBottom) vs \(dotTop)")
        }

        // 2. Fable's dot sits at Fable's own elapsed time, not the week's.
        let week = reading("Sample", .claude, hours: 168, used: 40, remaining: 42, weekly: true, now: now)
        let fable = reading("Sample Fable", .claude, hours: 168, used: 52, remaining: 168 * 0.82, fable: true, now: now)
        panel.update([week, fable])
        card.frame.size = card.fit(maxWidth: 476)
        card.appearance = NSAppearance(named: .darkAqua)
        let fableColor = card.docksidePalette.fable
        let fableImage = render(card)
        func box(_ fraction: Double, _ share: Double) -> NSRect {
            NSRect(x: chartX(fraction) - 2.5, y: chartY(share) - 2.5, width: 5, height: 5)
        }
        precondition(hasColor(fableColor, in: fableImage, region: box(0.18, 0.52)), "Fable's dot must sit at its own 18% elapsed")
        precondition(!hasColor(fableColor, in: fableImage, region: box(0.75, 0.52)), "Fable's dot must not use the week's 75%")

        // 3. A five-hour-only account with an empty weekly reading shows 18% and the 5h badge like one with no weekly.
        let five = reading("Sample 5h", .codex, hours: 5, used: 18, remaining: 3, now: now)
        let emptyWeek = UsageReading.empty("Sample", provider: .codex, duration: 7 * 86400, account: "Sample")
        func bubbleCell(_ readings: [UsageReading]) -> NSBitmapImageRep {
            panel.update(readings)
            panel.place(leftOf: dock)
            panel.contentView!.layoutSubtreeIfNeeded()
            let meters = descendants(panel.contentView!).compactMap { $0 as? UsageMetersView }.first!
            meters.now = now
            return render(meters)
        }
        for dark in [false, true] {
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let plain = bubbleCell([five])
            let withEmpty = bubbleCell([emptyWeek, five])
            precondition(regionPixels(plain, NSRect(origin: .zero, size: plain.size))
                         == regionPixels(withEmpty, NSRect(origin: .zero, size: withEmpty.size)),
                         "An empty weekly reading beside a live 5h one must draw exactly the five-hour-only cell (dark=\(dark))")
        }

        // 4. History: unsampled spikes, local-versus-feed sources, and key collisions.
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let reset = start + 7 * 86400
        let history = UsageHistory(file: nil)
        let source = UsageHistory.sourceID(nil)
        for (index, used) in [1.0, 2, 90, 3].enumerated() {
            history.record(account: "S", used: used, resetsAt: reset, duration: 7 * 86400, source: source,
                           at: start + Double(index) * 600)
        }
        precondition(history.series[UsageHistory.key("S", fable: false)]?.points.map(\.used) == [3],
                     "A fall after an unsampled spike must start a new window")
        let url = "https://feed.example/usage"
        precondition(UsageHistory.sourceID(url, fromFeed: true) != UsageHistory.sourceID(url, fromFeed: false)
                     && UsageHistory.sourceID(url, fromFeed: false) == UsageHistory.sourceID(nil),
                     "Feed and local readings need different sources")
        history.record(account: "L", used: 14, resetsAt: reset, duration: 7 * 86400,
                       source: UsageHistory.sourceID(url, fromFeed: false), at: start)
        history.record(account: "L", used: 29, resetsAt: reset, duration: 7 * 86400,
                       source: UsageHistory.sourceID(url, fromFeed: true), at: start + 600)
        precondition(history.series[UsageHistory.key("L", fable: false)]?.points.map(\.used) == [29],
                     "Switching from local cache to the feed at one URL must isolate history")
        history.record(account: "A", fable: true, used: 11, resetsAt: reset, duration: 7 * 86400, source: source, at: start)
        history.record(account: "A#fable", used: 77, resetsAt: reset, duration: 7 * 86400, source: source, at: start)
        precondition(history.series[UsageHistory.key("A", fable: true)]?.points.map(\.used) == [11]
                     && history.series[UsageHistory.key("A#fable", fable: false)]?.points.map(\.used) == [77],
                     "A Fable series and an account named like it must never share a key")
        let local = reading("Sample", .codex, hours: 168, used: 14, remaining: 84, weekly: true, now: now)
        let viaFeed = reading("Sample", .codex, hours: 168, used: 29, remaining: 84, weekly: true, now: now).markedFromFeed()
        let feedPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
        defer { feedPanel.stop() }
        feedPanel.update([local], feed: url)
        feedPanel.update([viaFeed], feed: url)
        precondition(feedPanel.usageHistory.series[UsageHistory.key("Sample", fable: false)]?.points.map(\.used) == [29],
                     "The bubble must keep a feed reading apart from the local reading of the same account")

        // Two Claude organizations with one reset time draw separate curves.
        let claudeReset = now + 84 * 3600
        func claude(_ used: Double) -> UsageReading {
            UsageReading(label: "Claude", provider: .claude, duration: 7 * 86400, used: used, resetsAt: claudeReset,
                         observedAt: now, stateIsOK: true, account: UsageClient.claudeAccount, isWeekly: true)
        }
        for feed in [nil, url] {
            let orgPanel = BubblePanel(usageHistory: UsageHistory(file: nil))
            defer { orgPanel.stop() }
            func curve(_ row: UsageReading) -> [Double] {
                orgPanel.usageOverlay.card.trajectoryCurve(BubblePanel.groups([row])[0], fable: false, reading: row, elapsed: 0.75,
                                                           endShare: row.used! / 100, weekDuration: 7 * 86400)
                    .measured.map { ($0.1 * 100).rounded() }
            }
            orgPanel.update([claude(53)], feed: feed, claudeOrganizationID: "org-a")
            precondition(curve(claude(54)) == [53, 54], "Org A draws its saved point: \(curve(claude(54)))")
            orgPanel.update([claude(62)], feed: feed, claudeOrganizationID: "org-b")
            precondition(orgPanel.usageHistory.series[UsageHistory.key("claude", fable: false)]?.points.map(\.used) == [62]
                         && curve(claude(63)) == [62, 63], "Org B's chart must not hold Org A's 53%: \(curve(claude(63)))")
        }

        // 5. Eleven reset badges at 330 points all draw, in tiers, clear of the caption.
        let colors: [String] = (0..<11).map { index in
            let color = NSColor(hue: 0.10 + CGFloat(index) * 0.075, saturation: 0.7, brightness: 0.9, alpha: 1)
                .usingColorSpace(.sRGB)!
            return String(format: "#%02X%02X%02X", Int((color.redComponent * 255).rounded()),
                          Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded()))
        }
        func crowd(_ hours: (Int) -> Double) -> [UsageReading] {
            colors.enumerated().map { index, hex in
                reading("Seat \(index)", .feed(colorHex: hex), hours: 168, used: 30, remaining: hours(index),
                        account: "Seat \(index)", weekly: true, now: now)
            }
        }
        card.appearance = NSAppearance(named: .darkAqua)
        let darkPalette = card.docksidePalette
        panel.update(crowd { 12 + Double($0) * 9 })
        card.frame.size = card.fit(maxWidth: 330)
        let stripWidth = card.bounds.width - 2 * pad
        let stripHeight = UsageOverlayView.timelineHeight(width: stripWidth, hours: (0..<11).map { 12 + Double($0) * 9 })
        precondition(stripHeight > 56, "Eleven badges at 330 points must add a tier")
        let strip = NSRect(x: pad, y: card.bounds.height - 12 - stripHeight, width: stripWidth, height: stripHeight)
        let middle = render(card)
        for (index, hex) in colors.enumerated() {
            let expected = darkPalette.provider(.feed(colorHex: hex))
            precondition(hasColor(expected, in: middle, region: strip, tolerance: 0.05), "Badge \(index) was dropped")
        }
        let edgeHours = (0..<11).map { 150 + Double($0) * 1.8 }
        panel.update(crowd { 150 + Double($0) * 1.8 })
        card.frame.size = card.fit(maxWidth: 330)
        let edge = render(card)
        let edgeHeight = UsageOverlayView.timelineHeight(width: stripWidth, hours: edgeHours)
        let edgeStrip = NSRect(x: pad, y: card.bounds.height - 12 - edgeHeight, width: stripWidth, height: edgeHeight)
        let captionWidth = ceil(textSize("WEEKLY RESETS", font: .systemFont(ofSize: 9.5, weight: .semibold)).width + 13 * 0.6)
        let caption = NSRect(x: 330 - pad - captionWidth - 1, y: edgeStrip.minY + 4, width: captionWidth + 2, height: 14)
        for (index, hex) in colors.enumerated() {
            let expected = darkPalette.provider(.feed(colorHex: hex))
            precondition(!hasColor(expected, in: edge, region: caption, tolerance: 0.05), "Badge \(index) overlaps the WEEKLY RESETS caption")
            precondition(hasColor(expected, in: edge, region: edgeStrip, tolerance: 0.05), "Edge badge \(index) was dropped")
        }

        // 6. Spark: an idle reply without speed keeps the last speed; an offline zero-lane reply drops stale lanes.
        let stamp = UsageDate.format(now)
        let busy = status("""
            {"reachable":true,"models":["Sample Model"],"tps":41.8,"tps_at":"\(stamp)","checked_at":"\(stamp)",
             "running":2,"waiting":0,"lanes_total":6,"lanes_ours":3}
            """)
        let idle = status("""
            {"reachable":true,"models":["Sample Model"],"running":0,"waiting":0,"lanes_total":6,"lanes_ours":3,
             "checked_at":"\(stamp)"}
            """)
        let afterIdle = SparkStatus.updated(after: idle, previous: busy, at: now)
        precondition(afterIdle?.speedText == "41.8" && afterIdle?.tpsAt == busy.tpsAt, "An idle reply must keep the cached speed")
        let offlineZero = status("""
            {"reachable":false,"running":0,"waiting":0,"lanes_total":0,"lanes_ours":0,"checked_at":"\(stamp)"}
            """)
        let afterOffline = SparkStatus.updated(after: offlineZero, previous: busy, at: now)
        precondition(afterOffline?.lanesTotal == 0 && afterOffline?.lanesOurs == 0 && afterOffline?.reachable == false
                     && afterOffline?.speedText == "41.8", "An offline zero-lane reply must not keep six stale lanes")

        // 7. Banked expiry lines stay visible beside a Fable row and the card grows by one row.
        let reset1 = BankedReset(kind: "full", title: "Full reset", expiresAt: now + 86400)
        func weekWith(_ resets: [BankedReset]?) -> UsageReading {
            UsageReading(label: "Sample", provider: .codex, duration: 168 * 3600, used: 40, resetsAt: now + 84 * 3600,
                         observedAt: now, stateIsOK: true, account: "Sample", isWeekly: true, bankedResets: resets)
        }
        let fableRow = reading("Sample Fable", .codex, hours: 168, used: 20, remaining: 84, fable: true, now: now)
        panel.update([weekWith(nil), fableRow])
        let plainHeight = card.fit(maxWidth: 476).height
        panel.update([weekWith([reset1]), fableRow])
        let bankedSize = card.fit(maxWidth: 476)
        card.frame.size = bankedSize
        precondition(bankedSize.height - plainHeight == 15, "Banked expiry beside Fable adds one 15-point row")
        let expiryRow = NSRect(x: 24, y: header + 9 + 36 + 80 + 15 + 1, width: 428, height: 13)
        precondition(inkBounds(render(card), expiryRow) != nil, "The banked expiry line must draw beside a Fable row")

        let firstExpiry = Calendar(identifier: .gregorian).nextDate(after: now,
                                                                   matching: DateComponents(month: 1, day: 4, hour: 12),
                                                                   matchingPolicy: .nextTime)!
        let resets = [0.0, 7, 14, 21].map { days in
            BankedReset(kind: "full", title: "Full reset", expiresAt: firstExpiry + days * 86400)
        }
        let neighbors = ["Second", "Third"].map { name in
            reading(name, .codex, hours: 168, used: 40, remaining: 48, account: name, weekly: true, now: now)
        }
        func fitResets(_ dates: [BankedReset]) -> NSSize {
            panel.update([weekWith(dates), fableRow] + neighbors)
            let size = card.fit(maxWidth: 644)
            card.frame.size = size
            return size
        }
        let compactPlain = fitResets([])
        let compactTwo = fitResets(Array(resets.prefix(2)))
        let compactFour = fitResets(resets)
        precondition(compactFour.width == 644 && compactTwo.height == compactPlain.height + 15
                     && compactFour.height == compactTwo.height + 15,
                     "Four expiries at 644 points must add a second expiry row: \(compactPlain), \(compactTwo), \(compactFour)")
        let expiryTop = UsageOverlayView.headerHeight(width: 644) + 9 + 36 + 80 + 15
        let expiryRows = NSRect(x: 24, y: expiryTop, width: 180, height: 30)
        let continuation = NSRect(x: 24, y: expiryTop + 15, width: 180, height: 15)
        for dark in [false, true] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            _ = fitResets(resets)
            let original = render(card)
            for index in resets.indices {
                var updated = resets
                updated[index] = BankedReset(kind: "full", title: "Full reset", expiresAt: resets[index].expiresAt + 86400)
                precondition(fitResets(updated) == compactFour)
                let region = index == 3 ? continuation : expiryRows
                precondition(regionPixels(original, region) != regionPixels(render(card), region),
                             "Changing expiry \(index + 1) must change the visible date (dark=\(dark))")
            }
            try save(original, name: dark ? "banked-resets-dark" : "banked-resets-light")
        }

        // 8. The red band stays out of every feed color, and Claude's approved orange is never flagged as red.
        let magentaRed = "#FF007B"
        precondition(isRed(feedColor(magentaRed)!), "The detector must catch the unremapped magenta-red fixture")
        var feedColors = [magentaRed]
        for hue in stride(from: 0.0, to: 1.0, by: 0.004) {
            for (saturation, brightness) in [(0.21, 0.5), (0.55, 0.9), (1.0, 1.0), (1.0, 0.45)] {
                let color = NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1).usingColorSpace(.sRGB)!
                feedColors.append(String(format: "#%02X%02X%02X", Int((color.redComponent * 255).rounded()),
                                         Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded())))
            }
        }
        let claudeFive = reading("Sample 5h", .claude, hours: 5, used: 62, remaining: 3, now: now)
        panel.update([week, claudeFive])
        card.frame.size = card.fit(maxWidth: 476)
        for dark in [false, true] {
            card.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let palette = DocksidePalette(dark: dark)
            precondition(!isRed(palette.provider(.claude)) && !isRed(palette.fiveHour(.claude)),
                         "Claude orange must not read as red (dark=\(dark))")
            if let pixel = firstRedPixel(render(card)) {
                preconditionFailure("Blended Claude orange must not read as red (dark=\(dark)): \(pixel)")
            }
            for hex in feedColors {
                let provider = UsageReading.Provider.feed(colorHex: hex)
                precondition(!isRed(palette.provider(provider)) && !isRed(palette.fiveHour(provider)),
                             "\(hex) stays red (dark=\(dark))")
            }
        }

        // 9. A very early, steep projection still draws toward 100%.
        let early = UsageReading(label: "Sample", provider: .codex, duration: 168 * 3600, used: 5,
                                 resetsAt: now + 168 * 3600 - 60, observedAt: now, stateIsOK: true, account: "Sample",
                                 isWeekly: true)
        panel.update([early])
        card.frame.size = card.fit(maxWidth: 476)
        let codex = darkPalette.provider(.codex)
        precondition(hasColor(codex, in: render(card), region: NSRect(x: 20, y: chartY(1) - 4, width: 16, height: 28),
                              tolerance: 0.1), "The projection must climb to 100% at 60 seconds elapsed and 5% used")

        // 10. A 2,000-character model name lays out instantly and keeps the state text whole.
        let longName = String(repeating: "m", count: 2000)
        let began = Date()
        let parts = UsageOverlayView.subtitleWidths(bold: longName, rest: " · 2 of 6 busy · 1 waiting", width: 428)
        precondition(Date().timeIntervalSince(began) < 0.05 && parts.name + parts.rest <= 428, "\(parts)")
    }

    private static func verifyLightTextContrast() {
        let light = DocksidePalette(dark: false)
        let providers: [UsageReading.Provider] = [.claude, .codex, .gemini, .grok, .deepseek, .openrouter,
                                                 .feed(colorHex: "#FF0000"), .feed(colorHex: "#B0FF9A")]
        let bubbleText = [light.primary, light.secondary, light.resetText] + providers.flatMap {
            [light.usageText($0, fiveHour: false), light.usageText($0, fiveHour: true)]
        }
        let tile = DocksidePalette.mix(light.plate, .black, light.tile.alphaComponent)
        for (background, text) in [(light.plate, bubbleText), (tile, [light.secondary, light.legible(light.spark)])] {
            let luminance = DocksidePalette.luminance(background)
            for color in text {
                let ratio = (luminance + 0.05) / (DocksidePalette.luminance(color) + 0.05)
                precondition(ratio >= 4.5, "Light-mode small text contrast is \(ratio):1 for \(color)")
            }
        }
    }

    private static func verifySettings() async throws {
        let suite = "Dockside-v07-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("http://localhost:1/example", forKey: "UsageFeedURL")
        defaults.set("Codex,Claude,Studio,Gemini", forKey: "UsageFeedAccounts")
        defaults.set("glass", forKey: DocksideSettings.themeKey)
        defaults.set(TemperatureUnit.celsius.rawValue, forKey: TemperatureUnit.preferenceKey)
        let settings = DocksideSettings(defaults: defaults)
        let strip = DockStripPanel()
        let usagePanel = BubblePanel(usageHistory: UsageHistory(file: nil))
        usagePanel.place(leftOf: dock)
        let stats = SystemStatsView(frame: NSRect(x: 0, y: 0, width: 372, height: 50))
        let surface = NSPanel(contentRect: NSRect(x: 120, y: 8, width: 372, height: 50),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        surface.contentView = stats
        surface.level = .statusBar
        surface.hidesOnDeactivate = false
        surface.orderFrontRegardless()
        defer { usagePanel.stop(); stats.dismissHover(); surface.orderOut(nil); strip.orderOut(nil) }
        stats.setStage(.normal, location: nil)
        await pump(until: { stats.canShowHover })
        stats.beginHover()
        precondition(stats.pendingHover)
        await pump(until: { !stats.pendingHover })
        precondition(!stats.statsOverlay.isVisible && stats.topAppsRefresh == nil,
                     "A hover without a Dock location must not start a repeating timer")
        stats.setStage(.normal, location: dock)
        let button = DockButton(provider: "com.example.desktop", providerSession: UUID().uuidString,
                                buttonID: "show-desktop", presentation: .desktopStrip, label: "Show Desktop",
                                tooltip: "", enabled: true, toggled: false, symbol: nil, registrationOrder: 0)
        strip.update([button])
        strip.place(at: dock)
        let originalWidth = strip.frame.width
        var visibility: [Bool] = []
        strip.onStatsVisibilityChanged = { visibility.append($0) }
        var changes = 0
        var simulatedLogin = false
        let controller = SettingsWindowController(settings: settings, onChange: {
            changes += 1
            usagePanel.setAlignment(settings.alignment)
            usagePanel.setSparkDisplay(lanes: settings.sparkLanes, historyMinutes: settings.sparkHistoryMinutes)
            usagePanel.place(leftOf: settings.enabled(.aiUsage) ? dock : nil)
            stats.setSettings(settings)
            stats.setTemperatureUnit(settings.unit)
            stats.setTheme(settings.theme)
            strip.setSettings(settings)
        }, loginEnabled: { simulatedLogin }, onLogin: { simulatedLogin = $0; return true })
        controller.occlusionState = { _ in .visible }
        controller.open()
        let window = controller.window!
        defer { window.close() }
        precondition(window.isVisible && window.canBecomeKey)
        precondition(window.contentViewController is NSSplitViewController)
        let content = window.contentView!
        content.layoutSubtreeIfNeeded()
        guard let split = window.contentViewController as? NSSplitViewController else { preconditionFailure() }
        let sidebar = split.splitViewItems[0].viewController.view
        let buttons = descendants(sidebar).compactMap { $0 as? NSButton }
        precondition(buttons.count == 4 && buttons.allSatisfy {
            let frame = sidebar.convert($0.bounds, from: $0)
            return frame.width > 120 && frame.height > 12 && sidebar.bounds.contains(frame)
        }, "Settings sidebar choices must fit the window")
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try save(render(content), name: "settings-" + mode)
            verifySidebarPill(buttons[0])
        }
        func buttonNamed(_ title: String) -> NSButton {
            descendants(content).compactMap { $0 as? NSButton }.first { $0.title == title }!
        }
        func change(_ preference: DocksideSettings.Toggle, to enabled: Bool) {
            let control = descendants(content).compactMap { $0 as? NSSwitch }
                .first { $0.identifier?.rawValue == preference.rawValue }!
            precondition(control.state != (enabled ? .on : .off))
            control.state = enabled ? .on : .off
            precondition(control.sendAction(control.action, to: control.target))
            precondition(DocksideSettings(defaults: UserDefaults(suiteName: suite)!).enabled(preference) == enabled)
        }

        change(.aiUsage, to: false)
        change(.spark, to: false)
        change(.systemStats, to: false)
        precondition(strip.hostedKeys == [button.key] && strip.frame.width < originalWidth && visibility == [false])
        change(.systemStats, to: true)
        precondition(strip.hostedKeys == [button.key] && strip.frame.width == originalWidth && visibility == [false, true])
        let login = descendants(content).compactMap { $0 as? NSSwitch }
            .first { $0.accessibilityLabel() == "Launch at Login" }!
        login.state = .on
        precondition(login.sendAction(login.action, to: login.target) && simulatedLogin)
        change(.aiUsage, to: true)
        let align = descendants(content).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains("Centered") }!
        let leftBeside = usagePanel.frame
        let rightBeside = strip.frame
        align.selectItem(withTitle: "Centered")
        precondition(align.sendAction(align.action, to: align.target) && settings.alignment == .centered)
        let left = usagePanel.frame
        let right = strip.frame
        let gap = BubblePanel.dockGap
        precondition(left.minX < leftBeside.minX && right.minX > rightBeside.minX)
        precondition(left.size == leftBeside.size && right.size == rightBeside.size)
        let leftCenter = (dock.screenFrame.minX + 4 + dock.frame.minX - gap) / 2
        let rightCenter = (dock.frame.maxX + gap + dock.screenFrame.maxX - 4) / 2
        precondition(abs(left.midX - leftCenter) <= 0.5, "The usage bubble center is \(left.midX), expected \(leftCenter)")
        precondition(abs(right.midX - rightCenter) <= 0.5, "The stats strip center is \(right.midX), expected \(rightCenter)")
        align.selectItem(withTitle: "Beside Dock")
        precondition(align.sendAction(align.action, to: align.target))
        precondition(usagePanel.frame == leftBeside && strip.frame == rightBeside && strip.hostedKeys == [button.key])

        // Spark Lanes and Spark History sit under Show Spark: Auto and 15 min by default, dim while Spark is off.
        func labeled<Control: NSView>(_ label: String, as _: Control.Type) -> Control {
            descendants(content).compactMap { $0 as? Control }.first { $0.accessibilityLabel() == label }!
        }
        let lanesPicker = labeled("Spark Lanes", as: NSPopUpButton.self)
        let lanesStepper = labeled("Spark Lanes stepper", as: NSStepper.self)
        let historySlider = labeled("Spark History", as: NSSlider.self)
        let sparkSwitch = descendants(content).compactMap { $0 as? NSSwitch }
            .first { $0.identifier?.rawValue == DocksideSettings.Toggle.spark.rawValue }!
        func top(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).maxY }
        precondition(top(sparkSwitch) > top(lanesPicker) && top(lanesPicker) > top(historySlider),
                     "Spark Lanes and Spark History sit directly under Show Spark, in that order")
        precondition(settings.sparkLanes == 0 && settings.sparkHistoryMinutes == 15 && historySlider.integerValue == 15
                     && lanesPicker.titleOfSelectedItem == "Auto" && defaults.object(forKey: DocksideSettings.sparkLanesKey) == nil,
                     "Spark defaults are Auto lanes and 15 minutes")
        precondition(descendants(content).compactMap { $0 as? NSTextField }
                        .contains { $0.stringValue.contains("15 min default, up to 2 hr") },
                     "The Spark History Settings caption displays 15 min default, up to 2 hr")
        precondition(!lanesPicker.isEnabled && !lanesStepper.isEnabled && !historySlider.isEnabled,
                     "The Spark rows are disabled while Show Spark is off")
        change(.spark, to: true)
        precondition(lanesPicker.isEnabled && lanesStepper.isEnabled && historySlider.isEnabled)
        let card = usagePanel.usageOverlay.card
        precondition(card.sparkLanes == 0 && card.sparkMinutes == 15)
        lanesPicker.selectItem(withTitle: "4 lanes")
        precondition(lanesPicker.sendAction(lanesPicker.action, to: lanesPicker.target) && settings.sparkLanes == 4
                     && defaults.integer(forKey: DocksideSettings.sparkLanesKey) == 4 && lanesStepper.integerValue == 4
                     && card.sparkLanes == 4, "Picking a lane count saves it and updates the bubble and overlay live")
        lanesStepper.integerValue = 7
        precondition(lanesStepper.sendAction(lanesStepper.action, to: lanesStepper.target) && settings.sparkLanes == 7
                     && lanesPicker.titleOfSelectedItem == "7 lanes" && card.sparkLanes == 7, "The stepper sets any count")
        lanesStepper.integerValue = 12
        precondition(lanesStepper.sendAction(lanesStepper.action, to: lanesStepper.target) && settings.sparkLanes == 12)
        lanesStepper.integerValue = 40
        precondition(lanesStepper.sendAction(lanesStepper.action, to: lanesStepper.target) && settings.sparkLanes == 16,
                     "Lane counts stop at 16")
        let reportedCaption = SettingsWindowController.lanesCaption(setting: 2, reported: 6)
        precondition(reportedCaption.contains("2 of 6") && reportedCaption.contains("+N")
                     && SettingsWindowController.lanesCaption(setting: 9, reported: 6).contains("idle")
                     && SettingsWindowController.lanesCaption(setting: 0, reported: 6).contains("6 now"))
        lanesPicker.selectItem(withTitle: "Auto")
        precondition(lanesPicker.sendAction(lanesPicker.action, to: lanesPicker.target) && settings.sparkLanes == 0
                     && card.sparkLanes == 0, "Auto returns to the lanes the Spark reports")
        historySlider.integerValue = 120
        precondition(historySlider.sendAction(historySlider.action, to: historySlider.target)
                     && settings.sparkHistoryMinutes == 120 && card.sparkMinutes == 120
                     && defaults.integer(forKey: DocksideSettings.sparkHistoryKey) == 120
                     && descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "2 hr" },
                     "The history slider reaches 2 hr and shows it")
        historySlider.integerValue = 5
        precondition(historySlider.sendAction(historySlider.action, to: historySlider.target)
                     && settings.sparkHistoryMinutes == 15, "Spark History never goes below 15 minutes")
        historySlider.integerValue = 50
        precondition(historySlider.sendAction(historySlider.action, to: historySlider.target)
                     && settings.sparkHistoryMinutes == 45 && card.sparkMinutes == 45,
                     "Spark History snaps to 15-minute steps")
        // The saved values survive closing and reopening Settings, and outside changes show on reopening.
        window.performClose(nil)
        controller.open()
        precondition(labeled("Spark History", as: NSSlider.self).integerValue == 45
                     && labeled("Spark Lanes", as: NSPopUpButton.self).titleOfSelectedItem == "Auto")
        defaults.set(5, forKey: DocksideSettings.sparkLanesKey)
        defaults.set(60, forKey: DocksideSettings.sparkHistoryKey)
        window.performClose(nil)
        controller.open()
        precondition(labeled("Spark Lanes", as: NSPopUpButton.self).titleOfSelectedItem == "5 lanes"
                     && labeled("Spark History", as: NSSlider.self).integerValue == 60
                     && labeled("Spark Lanes stepper", as: NSStepper.self).integerValue == 5,
                     "Reopening Settings shows the saved Spark values")
        settings.setSparkLanes(0)
        settings.setSparkHistoryMinutes(30)
        usagePanel.setSparkDisplay(lanes: 0, historyMinutes: 30)
        controller.syncSparkRows()
        change(.spark, to: false)
        let reportedController = SettingsWindowController(settings: settings, onChange: {}, loginEnabled: { false },
                                                          onLogin: { _ in true }, reportedLanes: { 6 })
        reportedController.occlusionState = { _ in .visible }
        reportedController.open()
        let reportedPicker = descendants(reportedController.window!.contentView!).compactMap { $0 as? NSPopUpButton }
            .first { $0.accessibilityLabel() == "Spark Lanes" }!
        precondition(reportedPicker.titleOfSelectedItem == "Auto (6)", "Auto shows the lanes the Spark reports")
        reportedController.window!.close()
        controller.open()

        buttonNamed("Accounts & Feed").performClick(nil)
        func field(_ label: String) -> NSTextField {
            descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }!
        }
        await pump(until: { NSApp.keyWindow === window })
        precondition(controller.isLiveTimerRunning, "The live refresh runs while Accounts & Feed is on screen")
        verifySettingsShortcuts(window, field: field("Usage Feed URL"))
        precondition(!window.isVisible && !controller.isLiveTimerRunning, "Closing Settings stops the live refresh")
        controller.open()
        precondition(controller.isLiveTimerRunning, "Reopening Accounts & Feed restarts the live refresh")
        var url = field("Usage Feed URL")
        func showsURLError() -> Bool {
            descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Enter a valid HTTP or HTTPS URL." }
        }
        type("ftp://nope", into: url, in: window)
        buttonNamed("Apply").performClick(nil)
        precondition(showsURLError())
        controller.refreshLive()
        precondition(showsURLError(), "The live refresh must not overwrite the URL error")
        type("http://localhost:1/edit", into: url, in: window)
        precondition(!showsURLError(), "Editing the URL clears its error")
        type("ftp://nope", into: url, in: window)
        buttonNamed("Apply").performClick(nil)
        precondition(showsURLError())
        buttonNamed("General").performClick(nil)
        buttonNamed("Accounts & Feed").performClick(nil)
        url = field("Usage Feed URL")
        precondition(url.stringValue == "http://localhost:1/example" && !showsURLError(),
                     "Returning to Accounts & Feed shows the saved URL without the old error")
        type("ftp://nope", into: url, in: window)
        buttonNamed("Apply").performClick(nil)
        buttonNamed("Clear").performClick(nil)
        precondition(!showsURLError(), "Clear removes the URL error")
        type("http://localhost:1/updated", into: url, in: window)
        buttonNamed("Apply").performClick(nil)
        precondition(UsageClient.feedURL(in: defaults)?.path == "/updated")
        type("", into: url, in: window)
        window.makeFirstResponder(nil)
        precondition(UsageClient.feedURL(in: defaults)?.path == "/updated",
                     "Ending feed URL editing without Apply must not clear saved UsageFeedURL")
        precondition(settings.accounts().first?.name == "Codex")
        let reorder = descendants(content).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Move Studio up" }!
        reorder.performClick(nil)
        precondition(settings.accounts().map(\.name) == ["Codex", "Studio", "Claude", "Gemini"])
        buttonNamed("Studio").performClick(nil)
        precondition(!settings.accountEnabled("studio"))
        precondition(!settings.displayedReadings(usage(at: Date())).contains { $0.account == "Studio" })
        precondition(!descendants(content).compactMap { $0 as? NSTextField }
            .contains { $0.accessibilityLabel() == "Claude Organization ID" }, "Account rows start collapsed")
        descendants(content).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Expand Claude" }!.performClick(nil)
        let organization = field("Claude Organization ID")
        type("  example-organization  ", into: organization, in: window)
        precondition(defaults.string(forKey: "ClaudeOrganizationID") == "example-organization",
                     "Typing must persist before the field editor resigns")
        buttonNamed("Codex").performClick(nil)
        precondition(!settings.accountEnabled("codex")
                     && defaults.string(forKey: "ClaudeOrganizationID") == "example-organization")
        type("close-organization", into: organization, in: window)
        window.performClose(nil)
        precondition(!window.isVisible && defaults.string(forKey: "ClaudeOrganizationID") == "close-organization")

        defaults.set("http://localhost:1/fresh", forKey: "UsageFeedURL")
        defaults.set("Sample,Codex", forKey: "UsageFeedAccounts")
        defaults.set("fresh-organization", forKey: "ClaudeOrganizationID")
        defaults.set(true, forKey: DocksideSettings.Toggle.spark.rawValue)
        settings.setAccount("codex", enabled: true)
        controller.open()
        precondition(field("Usage Feed URL").stringValue == "http://localhost:1/fresh"
                     && field("Claude Organization ID").stringValue == "fresh-organization")
        precondition(buttonNamed("Sample").state == .on && buttonNamed("Codex").state == .on)
        precondition(!descendants(content).compactMap { $0 as? NSButton }.contains { $0.title == "Studio" })
        buttonNamed("Clear").performClick(nil)
        precondition(UsageClient.feedURL(in: defaults) == nil)
        precondition(defaults.string(forKey: "UsageFeedAccounts") == "Sample,Codex")

        // Option C: provider rows start collapsed; each drawer holds that account's sources.
        func controls<Control: NSView>(_ root: NSView, _ type: Control.Type = Control.self) -> [Control] {
            descendants(root).compactMap { $0 as? Control }
        }
        defaults.set("http://localhost:1/option-c", forKey: "UsageFeedURL")
        defaults.set("Claude,Bryten,Codex,Gemini", forKey: "UsageFeedAccounts")
        defaults.removeObject(forKey: DocksideSettings.accountSourcesKey)
        for key in ["claude", "bryten", "codex", "gemini", "studio", "sample"] { settings.setAccount(key, enabled: true) }
        var snapshot: UsageSourceSnapshot?
        var optionChanges = 0
        let optionC = SettingsWindowController(settings: settings, onChange: { optionChanges += 1 },
                                               loginEnabled: { false }, onLogin: { _ in true },
                                               sourceStatus: { snapshot })
        optionC.occlusionState = { _ in .visible }
        optionC.open(section: .accounts)
        let cWindow = optionC.window!
        let cContent = cWindow.contentView!
        defer { cWindow.close() }
        cContent.layoutSubtreeIfNeeded()
        func disclosure(_ label: String) -> NSButton { controls(cContent, NSButton.self).first { $0.accessibilityLabel() == label }! }
        func sourceBox(_ title: String, of account: String? = nil) -> NSButton {
            controls(cContent, NSButton.self).first {
                $0.title == title && $0.identifier?.rawValue.contains("|") == true
                    && (account == nil || $0.identifier?.rawValue.hasPrefix(account! + "|") == true)
            }!
        }
        func texts() -> [String] { controls(cContent, NSTextField.self).map(\.stringValue) }
        let accountNames = settings.accounts().map(\.name)
        precondition(Set(accountNames) == ["Claude", "Bryten", "Codex", "Gemini"] && accountNames.count == 4, "\(accountNames)")
        precondition(controls(cContent, NSButton.self).filter { ["▸", "▾"].contains($0.title) }.map(\.title) == Array(repeating: "▸", count: 4),
                     "Every account row starts collapsed")
        precondition(!controls(cContent, NSButton.self).contains { $0.identifier?.rawValue.contains("|") == true }
                     && !texts().contains("Claude Organization ID"), "A collapsed row shows no source or organization controls")
        precondition(optionC.isLiveTimerRunning)
        precondition(controls(cContent, NSPopUpButton.self).first { $0.accessibilityLabel() == "Polling Cadence" }?.titleOfSelectedItem
                     == "Fast (15s / 60s)", "Fast is the default cadence")
        precondition(accountNames.allSatisfy { name in controls(cContent, NSButton.self).contains { $0.title == name } })
        precondition(texts().filter { $0 == "No data" }.count == 4, "Rows with no reading yet say No data: \(texts())")
        let observed = Date().addingTimeInterval(-12)
        snapshot = UsageSourceSnapshot(accounts: [
            "claude": AccountSourceStatus(enabledSources: [.feed, .claudeDesktopCache, .localT3Logs], activeSource: .localT3Logs,
                                          activeObservedAt: observed,
                                          perSourceObservedAt: [.localT3Logs: observed, .claudeDesktopCache: Date().addingTimeInterval(-240)]),
            "bryten": AccountSourceStatus(enabledSources: [.feed], activeSource: .feed, activeObservedAt: Date().addingTimeInterval(-3 * 3600),
                                          perSourceObservedAt: [.feed: Date().addingTimeInterval(-3 * 3600)])
        ], feedConnected: true, feedLastUpdatedAt: observed, feedAccountCount: 4)
        optionC.sourceStatusChanged()
        precondition(texts().contains("T3 Logs") && texts().contains { ["12s", "13s", "14s"].contains($0) }
                     && texts().contains("Feed") && texts().contains("3h"), "Pills and ages show the live source: \(texts())")
        precondition(texts().contains { $0.hasPrefix("Connected · 4 feed accounts · updated 1") && $0.hasSuffix("s ago") }, "\(texts())")
        precondition(SettingsWindowController.ageText(nil) == "—" && SettingsWindowController.ageText(Date().addingTimeInterval(-259_200)) == "3d"
                     && SettingsWindowController.ageText(Date().addingTimeInterval(60)) == "0s")

        disclosure("Expand Claude").performClick(nil)
        precondition(disclosure("Collapse Claude").title == "▾" && disclosure("Expand Bryten").title == "▸")
        precondition(["Usage Feed", "Claude Desktop Cache", "Local T3 Logs"].allSatisfy { sourceBox($0).state == .on && sourceBox($0).isEnabled },
                     "Every source is on by default")
        precondition(texts().contains("Merge rule: Freshest wins. Dockside reads no credentials.")
                     && texts().contains("4m") && texts().contains("Claude Organization ID"), "\(texts())")
        precondition(controls(cContent, NSTextField.self).first { $0.accessibilityLabel() == "Claude Organization ID" } != nil)
        let before = optionChanges
        sourceBox("Claude Desktop Cache").performClick(nil)
        precondition(settings.enabledSources(for: "claude") == [.feed, .localT3Logs] && optionChanges == before + 1)
        sourceBox("Usage Feed").performClick(nil)
        sourceBox("Local T3 Logs").performClick(nil)
        precondition(settings.enabledSources(for: "claude").isEmpty && texts().contains("No source"),
                     "Unchecking every source shows No source: \(texts())")
        sourceBox("Local T3 Logs").performClick(nil)
        precondition(settings.enabledSources(for: "claude") == [.localT3Logs] && !texts().contains("No source"))
        disclosure("Collapse Claude").performClick(nil)
        precondition(!texts().contains("Claude Organization ID") && disclosure("Expand Claude").title == "▸")
        for name in ["Bryten", "Codex", "Gemini"] { disclosure("Expand \(name)").performClick(nil) }
        precondition(sourceBox("Local Codex CLI").state == .on && sourceBox("Local agy CLI").state == .on
                     && controls(cContent, NSButton.self).filter { $0.title == "Usage Feed" && $0.identifier?.rawValue.contains("|") == true }.count == 3)
        precondition(texts().contains("Supplied by the configured Usage Feed.") && texts().filter { $0 == "Merge rule: Freshest wins." }.count == 2)
        settings.setSource(.feed, enabled: false, for: "bryten")
        precondition(settings.activeSources(for: "bryten").isEmpty)
        optionC.refreshLive()
        precondition(texts().contains("No source"))
        settings.defaults.removeObject(forKey: DocksideSettings.accountSourcesKey)
        // Feed accounts are edited as one comma-separated list.
        func optionField(_ label: String) -> NSTextField { controls(cContent, NSTextField.self).first { $0.accessibilityLabel() == label }! }
        precondition(optionField("Feed Accounts").stringValue == "Claude, Bryten, Codex, Gemini")
        type("Claude, bryten admin, Bryten Admin, ", into: optionField("Feed Accounts"), in: cWindow)
        controls(cContent, NSButton.self).first { $0.accessibilityLabel() == "Apply Feed Accounts" }!.performClick(nil)
        precondition(defaults.string(forKey: "UsageFeedAccounts") == "Claude,bryten admin"
                     && optionField("Feed Accounts").stringValue == "Claude, bryten admin"
                     && settings.accounts().map(\.key).contains("bryten admin") && !settings.accounts().map(\.key).contains("bryten"),
                     "Applying Feed Accounts saves a clean list and refreshes the rows: \(settings.accounts().map(\.key))")
        precondition(controls(cContent, NSButton.self).contains { $0.title == "bryten admin" } && optionChanges > before)
        // The feed's own status and the unavailable Usage Feed source.
        disclosure("Expand Claude").performClick(nil)
        precondition(sourceBox("Usage Feed", of: "claude").isEnabled)
        controls(cContent, NSButton.self).first { $0.title == "Clear" }!.performClick(nil)
        precondition(!sourceBox("Usage Feed", of: "claude").isEnabled && sourceBox("Usage Feed", of: "claude").state == .off
                     && texts().contains("Not set up") && texts().contains("Local only. Uses supported apps on this Mac."),
                     "Without a feed URL the Usage Feed source is disabled: \(texts())")
        // Polling cadence.
        let cadence = controls(cContent, NSPopUpButton.self).first { $0.accessibilityLabel() == "Polling Cadence" }!
        precondition(cadence.itemTitles == ["Fast (15s / 60s)", "Balanced (30s / 60s)", "Calm (60s / 180s)"])
        cadence.selectItem(withTitle: "Calm (60s / 180s)")
        precondition(cadence.sendAction(cadence.action, to: cadence.target) && settings.pollingCadence == .calm)
        defaults.set("balanced", forKey: PollingCadence.preferenceKey)
        optionC.syncMenuSelections()
        precondition(cadence.titleOfSelectedItem == "Balanced (30s / 60s)")
        // Fit and appearance.
        let scrollView = controls(cContent, NSScrollView.self).first!
        let document = scrollView.documentView!
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            cWindow.appearance = NSAppearance(named: appearance)
            cContent.layoutSubtreeIfNeeded()
            document.layoutSubtreeIfNeeded()
            for view in descendants(document) where !view.isHidden {
                let frame = document.convert(view.bounds, from: view)
                precondition(frame.maxX <= document.bounds.maxX + 0.5 && frame.minX >= document.bounds.minX - 0.5,
                             "\(String(describing: Swift.type(of: view))) overflows the Accounts page: \(frame) in \(document.bounds)")
            }
            let name = appearance == .aqua ? "light" : "dark"
            try save(render(document), name: "settings-accounts-expanded-" + name)
            while let open = controls(cContent, NSButton.self).first(where: { $0.accessibilityLabel()?.hasPrefix("Collapse") == true }) {
                open.performClick(nil)
            }
            document.layoutSubtreeIfNeeded()
            try save(render(document), name: "settings-accounts-collapsed-" + name)
            precondition(document.frame.height < 760, "Collapsed rows keep every account above the fold: \(document.frame.height)")
            for _ in 0..<2 { controls(cContent, NSButton.self).first { $0.title == "▸" }!.performClick(nil) }
        }
        // The live refresh runs only on the Accounts page of a visible window.
        controls(cContent, NSButton.self).first { $0.title == "General" }!.performClick(nil)
        precondition(!optionC.isLiveTimerRunning, "Leaving Accounts & Feed stops the live refresh")
        controls(cContent, NSButton.self).first { $0.title == "Accounts & Feed" }!.performClick(nil)
        precondition(optionC.isLiveTimerRunning)
        var occlusion: NSWindow.OcclusionState = []
        optionC.occlusionState = { _ in occlusion }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: cWindow)
        precondition(!optionC.isLiveTimerRunning, "A covered window pauses the live refresh")
        occlusion = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: cWindow)
        precondition(optionC.isLiveTimerRunning, "Uncovering the window resumes the live refresh")
        cWindow.orderOut(nil)
        await pump(until: { !optionC.isLiveTimerRunning })
        precondition(!optionC.isLiveTimerRunning, "Hiding the window stops the live refresh")
        cWindow.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: cWindow)
        precondition(optionC.isLiveTimerRunning)
        cWindow.performClose(nil)
        precondition(!optionC.isLiveTimerRunning && !cWindow.isVisible)
        controller.open()

        buttonNamed("General").performClick(nil)
        window.performClose(nil)
        defaults.set(false, forKey: DocksideSettings.Toggle.spark.rawValue)
        controller.open()
        precondition(descendants(content).compactMap { $0 as? NSSwitch }
            .first { $0.identifier?.rawValue == DocksideSettings.Toggle.spark.rawValue }?.state == .off,
                     "Reopening General must refresh external toggle changes")
        buttonNamed("Appearance").performClick(nil)
        let theme = descendants(content).compactMap { $0 as? NSPopUpButton }.first!
        precondition(theme.titleOfSelectedItem == "Glass")
        theme.selectItem(withTitle: "Pixel")
        precondition(theme.sendAction(theme.action, to: theme.target) && settings.theme == .pixel)
        defaults.set("material", forKey: DocksideSettings.themeKey)
        controller.syncMenuSelections()
        precondition(theme.titleOfSelectedItem == "Material")

        buttonNamed("Resources").performClick(nil)
        let unit = descendants(content).compactMap { $0 as? NSPopUpButton }.first!
        precondition(unit.titleOfSelectedItem == "°C")
        unit.selectItem(withTitle: "°F")
        precondition(unit.sendAction(unit.action, to: unit.target) && settings.unit == .fahrenheit)
        change(.comet, to: false)
        change(.peak, to: false)
        precondition(changes >= 12)

        var realSamples: [SystemStatsReading] = []
        let sampler = SystemStatsPoller { realSamples.append($0) }
        sampler.start()
        try await Task.sleep(for: .seconds(3))
        sampler.stop()
        precondition(realSamples.count >= 2 && realSamples.contains { $0.cpuPercent != nil })
        precondition((1.5...2.6).contains(realSamples[1].sampledAt.timeIntervalSince(realSamples[0].sampledAt)),
                     "System Stats polls every 2 seconds")
        let now = Date()
        for index in 0..<34 {
            let wave = Double((index * 7) % 25)
            stats.update(SystemStatsReading(cpuPercent: 48 + wave, gpuPercent: 32 + wave,
                                            memoryPercent: 46 + wave, temperatureCelsius: 53 + wave,
                                            topGPUApp: ("Sample App", 23), swapUsedBytes: 2_147_483_648,
                                            sampledAt: now + Double(index - 33) * 2))
        }
        precondition(stats.historySampleCount == 31)
        window.orderOut(nil)
        stats.setTheme(settings.theme)
        stats.beginHover()
        await pump(until: { stats.statsOverlay.isVisible })
        let refresh = stats.topAppsRefresh
        precondition(refresh?.isValid == true)
        let overlay = stats.statsOverlay
        let overlayWords = overlay.card.accessibilityValue() as? String ?? ""
        precondition(overlayWords.components(separatedBy: "60-second peak").count == 5, overlayWords)
        precondition(overlayWords.contains("Swap 2") && overlayWords.contains("Sample App"), overlayWords)
        await pump(until: {
            let current = overlay.card.accessibilityValue() as? String ?? ""
            return !current.contains("Loading")
        })
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            stats.appearance = NSAppearance(named: appearance)
            overlay.card.appearance = stats.appearance
            stats.update(SystemStatsReading(cpuPercent: 60, gpuPercent: 67, memoryPercent: 72,
                                            temperatureCelsius: 65, topGPUApp: ("Sample App", 23),
                                            swapUsedBytes: 2_147_483_648, sampledAt: now + 2))
            let image = render(overlay.card)
            try save(image, name: appearance == .aqua ? "stats-overlay-light" : "stats-overlay-dark")
            precondition(hasColor(overlay.card.docksidePalette.cpu, in: image))
            precondition(hasColor(overlay.card.docksidePalette.gpu, in: image))
        }
        let full = strip.frame.width
        change(.gpu, to: false)
        precondition(strip.frame.width < full)
        stats.beginHover()
        await pump(until: { overlay.isVisible })
        let filteredRefresh = stats.topAppsRefresh
        precondition(filteredRefresh?.isValid == true)
        let filtered = overlay.card.accessibilityValue() as? String ?? ""
        precondition(filtered.components(separatedBy: "60-second peak").count == 4 && !filtered.contains("GPU"), filtered)
        try await verifyStatsZoom(stats, overlay: overlay)
        change(.gpu, to: true)
        try await verifyStatsRepairs(stats, overlay: overlay)
        stats.setStage(.normal, location: nil)
        precondition(refresh?.isValid == false && filteredRefresh?.isValid == false
                     && stats.topAppsRefresh == nil && !overlay.isVisible)
    }


    /// Puts the stats strip, its overlay panel and the overlay card in one appearance and refreshes the readings, so the
    /// tile colors the strip hands the overlay come from that appearance too.
    private static func restyleStats(dark: Bool, _ stats: SystemStatsView, _ overlay: StatsHoverPanel,
                                     reading: ((Date) -> SystemStatsReading)? = nil) {
        let name = NSAppearance(named: dark ? .darkAqua : .aqua)
        stats.appearance = name
        overlay.appearance = name
        overlay.card.appearance = name
        // The next reading lands two seconds after the last, so the 60-second charts keep their history.
        let at = (stats.lastSampleTime ?? Date()).addingTimeInterval(2)
        stats.update(reading?(at) ?? SystemStatsReading(cpuPercent: 60, gpuPercent: 67, memoryPercent: 72, temperatureCelsius: 65,
                                                        topGPUApp: ("Sample App", 23), swapUsedBytes: 2_147_483_648, sampledAt: at))
    }

    private static func verifyStatsZoom(_ stats: SystemStatsView, overlay: StatsHoverPanel) async throws {
        let card = overlay.card
        card.transition.reduceMotion = { false }
        let away = NSPoint(x: 1800, y: 900)
        // Clicks happen with the pointer over the card, so the pointer is held there.
        var pointer = NSPoint(x: overlay.frame.midX, y: overlay.frame.minY + 20)
        stats.pointerLocation = { pointer }
        precondition(overlay.isVisible && card.zoom == nil && !overlay.isWatchingEscape)
        let overviewWidth = card.frame.width
        let overviewFrame = overlay.frame
        precondition(overviewWidth == 520 && overviewFrame.width == 520 && overviewFrame.height >= 322,
                     "The stats overview is 520 points wide and at least as tall as the zoom: \(overviewFrame)")
        func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }
        func click(_ point: NSPoint) { card.mouseDown(with: mouseEvent(.leftMouseDown, in: card, at: point)) }
        func move(_ point: NSPoint) { card.mouseMoved(with: mouseEvent(.mouseMoved, in: card, at: point)) }
        let metrics = card.tiles.map(\.metric)
        precondition(metrics.contains(.cpu) && metrics.contains(.ram), "\(metrics)")
        func tileRect(_ metric: SystemStatsView.Metric) -> NSRect { card.tileRect(at: metrics.firstIndex(of: metric)!) }

        move(center(tileRect(.cpu)))
        precondition(card.hoverMetric == .cpu, "Hovering a stats tile highlights it")
        click(center(tileRect(.cpu)))
        precondition(card.zoom == .cpu && card.frame.width == 520 && overlay.isWatchingEscape,
                     "Clicking CPU zooms inside the same 520-point panel and watches Esc: \(String(describing: card.zoom)) \(card.frame.size) \(overlay.isWatchingEscape) hover=\(String(describing: card.hoverMetric)) rect=\(tileRect(.cpu)) pref=\(card.preferredSize) panel=\(overlay.frame) tiles=\(card.tiles.count)")
        for dark in [true, false] {
            restyleStats(dark: dark, stats, overlay)
            let image = render(card)
            try save(image, name: "zoom-cpu-" + (dark ? "dark" : "light"))
            precondition(firstRedPixel(image, minimumChroma: 60) == nil, "CPU zoom has no red (dark=\(dark))")
            precondition(hasColor(DocksidePalette(dark: dark).cpu, in: image),
                         "The CPU zoom draws its curve in the \(dark ? "dark" : "light") palette's CPU color")
        }
        // The overlay draws its tile colors from its own appearance, even beside a strip in the other one.
        stats.appearance = NSAppearance(named: .darkAqua)
        overlay.appearance = NSAppearance(named: .aqua)
        card.appearance = NSAppearance(named: .aqua)
        stats.update(SystemStatsReading(cpuPercent: 60, gpuPercent: 67, memoryPercent: 72, temperatureCelsius: 65,
                                        topGPUApp: ("Sample App", 23), swapUsedBytes: 2_147_483_648,
                                        sampledAt: (stats.lastSampleTime ?? Date()).addingTimeInterval(2)))
        let mixed = render(card)
        precondition(hasColor(DocksidePalette(dark: false).cpu, in: mixed) && !hasColor(DocksidePalette(dark: true).cpu, in: mixed),
                     "A light overlay beside a dark strip draws the light CPU color, not the strip's")
        let chart = card.chartRect
        let inside = NSPoint(x: chart.maxX - 30, y: chart.midY)
        move(inside)
        precondition(card.scrub != nil && card.scrubLines(at: inside).first.map { $0.hasPrefix("−") || $0 == "now" } == true,
                     "Scrubbing the chart names the time: \(card.scrubLines(at: inside))")
        move(center(card.backRect))
        precondition(card.hoverBack)
        click(center(card.backRect))
        precondition(card.zoom == nil && card.frame.width == overviewWidth && !overlay.isWatchingEscape && overlay.isVisible,
                     "← All stats returns to the tiles")

        click(center(tileRect(.ram)))
        precondition(card.zoom == .ram && card.frame.width == 520)
        for dark in [true, false] {
            restyleStats(dark: dark, stats, overlay)
            let image = render(card)
            try save(image, name: "zoom-ram-" + (dark ? "dark" : "light"))
            precondition(firstRedPixel(image, minimumChroma: 60) == nil, "RAM zoom has no red (dark=\(dark))")
        }
        let ramLines = card.scrubLines(at: inside)
        precondition(ramLines.contains { $0.contains("GB") }, "The RAM scrub reads in gigabytes: \(ramLines)")
        await pressEscape(in: overlay) { card.zoom == nil }
        precondition(card.zoom == nil && !overlay.isWatchingEscape, "Esc returns from the zoom")

        // The live transition snapshots follow the overlay's appearance, and no layer stays behind.
        for dark in [false, true] {
            restyleStats(dark: dark, stats, overlay)
            let palette = DocksidePalette(dark: dark)
            click(center(tileRect(.cpu)))
            precondition(card.transition.isActive && card.transition.layerCount == 2, "\(dark ? "dark" : "light"): the stats transition runs")
            for (side, layer) in [("card", card.transition.foreground), ("overview", card.transition.background)] {
                let image = layerImage(layer)
                let ink = inkCounts(image)
                precondition(hasColor(palette.primary, in: image) && (dark ? ink.light > ink.dark : ink.dark > ink.light),
                             "\(dark ? "dark" : "light") stats \(side) snapshot keeps its own appearance's ink: \(ink)")
                precondition(hasColor(palette.cpu, in: image), "\(dark ? "dark" : "light") stats \(side) snapshot draws the \(dark ? "dark" : "light") CPU color")
                try save(image, name: "transition-stats-\(dark ? "dark" : "light")-\(side)")
            }
            await pump(until: { !card.transition.isActive })
            precondition(card.transition.layerCount == 0 && card.subviews.isEmpty, "No stats layer stays after the transition")
            card.exitZoom()
            await pump(until: { !card.transition.isActive })
            precondition(card.zoom == nil && card.transition.layerCount == 0 && card.subviews.isEmpty)
        }

        // Hiding cuts a running transition; Reduce Motion skips it.
        click(center(tileRect(.cpu)))
        precondition(card.transition.isActive)
        overlay.orderOut(nil)
        precondition(!card.transition.isActive && card.transition.layerCount == 0 && card.zoom == nil && card.subviews.isEmpty,
                     "Hiding the stats overlay cancels the transition and removes its layers")
        stats.pointerLocation = { NSEvent.mouseLocation }
        stats.beginHover()
        await pump(until: { overlay.isVisible })
        stats.pointerLocation = { pointer }
        card.transition.reduceMotion = { true }
        let quietStarts = card.transition.startedCount
        click(center(tileRect(.cpu)))
        precondition(card.zoom == .cpu && !card.transition.isActive && card.transition.startedCount == quietStarts
                     && overlay.frame == overviewFrame, "Reduce Motion zooms the stats overlay at once")
        card.exitZoom()
        precondition(card.zoom == nil && !card.transition.isActive)
        card.transition.reduceMotion = { false }

        // A pointer that has not moved since the card changed size keeps the overlay; one that really left closes it.
        click(center(tileRect(.cpu)))
        precondition(card.zoom == .cpu)
        pointer = NSPoint(x: overlay.frame.minX + 6, y: overlay.frame.midY)
        click(center(card.backRect))
        precondition(card.zoom == nil && overlay.frame == overviewFrame && overlay.frame.contains(pointer),
                     "The overview keeps the panel and the pointer inside it: \(overlay.frame) vs \(pointer)")
        overlay.onHover?(false)
        await settle(0.9)
        precondition(overlay.isVisible, "An unmoved pointer must not close the overlay")
        stats.pointerLocation = { NSPoint(x: overlay.frame.midX, y: overlay.frame.midY) }
        overlay.onHover?(false)
        await settle(0.6)
        precondition(overlay.isVisible, "A pointer over the overlay keeps it open")
        stats.pointerLocation = { NSPoint(x: 1700, y: 800) }
        overlay.onHover?(false)
        await pump(until: { !overlay.isVisible })
        precondition(card.zoom == nil && !overlay.isWatchingEscape, "Leaving closes the overlay and resets the zoom")
        // Esc while a close is already pending must not cancel it, and Esc with the pointer already outside closes too.
        for pending in [true, false] {
            stats.pointerLocation = { NSEvent.mouseLocation }
            stats.beginHover()
            await pump(until: { overlay.isVisible })
            pointer = NSPoint(x: overlay.frame.midX, y: overlay.frame.minY + 20)
            stats.pointerLocation = { pointer }
            click(center(tileRect(.cpu)))
            precondition(card.zoom == .cpu && overlay.isWatchingEscape)
            pointer = away
            if pending { overlay.onHover?(false) }
            await pressEscape(in: overlay) { card.zoom == nil }
            await pump(until: { !overlay.isVisible })
            precondition(!overlay.isVisible && card.zoom == nil && !overlay.isWatchingEscape,
                         "Esc must not strand the stats overlay open (close pending: \(pending))")
        }
        stats.pointerLocation = { NSEvent.mouseLocation }
        stats.beginHover()
        await pump(until: { overlay.isVisible })
        precondition(card.zoom == nil && card.frame.width == overviewWidth, "The next hover opens on the tiles")
        print("PASS System Stats tiles zoom to CPU and RAM detail, scrub, return with the pill and Esc, and stay open under a still pointer")
    }

    private static func type(_ text: String, into field: NSTextField, in window: NSWindow) {
        precondition(window.makeFirstResponder(field))
        let editor = field.currentEditor() as! NSTextView
        let range = NSRange(location: 0, length: (editor.string as NSString).length)
        editor.insertText(text, replacementRange: range)
    }

    private static func verifySettingsShortcuts(_ window: NSWindow, field: NSTextField) {
        let general = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general))!
        let fixture = class_getClassMethod(NSPasteboard.self, #selector(NSPasteboard.docksideCheckPasteboard))!
        method_exchangeImplementations(general, fixture)
        defer { method_exchangeImplementations(general, fixture); isolatedPasteboard.releaseGlobally() }
        precondition(NSApp.activationPolicy() == .accessory && NSApp.keyWindow === window)
        precondition(window.makeFirstResponder(field))
        let editor = field.currentEditor() as! NSTextView
        let initial = editor.string
        let replacement = "https://example.test/feed"
        isolatedPasteboard.clearContents()
        precondition(isolatedPasteboard.setString(replacement, forType: .string))
        let menu = NSApp.mainMenu!
        func press(_ character: String, code: UInt16, shift: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                         modifierFlags: shift ? [.command, .shift] : [.command],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, characters: character, charactersIgnoringModifiers: character,
                                         isARepeat: false, keyCode: code)!
            menu.update()
            precondition(menu.performKeyEquivalent(with: event),
                         "Settings menu failed to route \(shift ? "Cmd-Shift" : "Cmd")-\(character)")
        }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        press("a", code: 0)
        precondition(editor.selectedRange() == NSRange(location: 0, length: (initial as NSString).length))
        press("v", code: 9)
        precondition(editor.string == replacement, "Paste must replace the selected URL")
        press("a", code: 0)
        isolatedPasteboard.clearContents()
        press("c", code: 8)
        precondition(isolatedPasteboard.string(forType: .string) == replacement && editor.string == replacement)
        isolatedPasteboard.clearContents()
        press("x", code: 7)
        precondition(isolatedPasteboard.string(forType: .string) == replacement && editor.string.isEmpty)
        // The synthetic menu calls run in one event. Give the native typing action its own undo group.
        let undo = editor.undoManager!
        let groupsByEvent = undo.groupsByEvent
        undo.removeAllActions()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        editor.insertText(replacement, replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        undo.endUndoGrouping()
        press("z", code: 6)
        precondition(editor.string.isEmpty, "Undo must remove the typed URL")
        press("Z", code: 6, shift: true)
        precondition(editor.string == replacement, "Redo must restore the typed URL")
        undo.groupsByEvent = groupsByEvent
        precondition(field.currentEditor() === editor)
        press("w", code: 13)
    }

    private static func verifySidebarPill(_ button: NSButton) {
        precondition(button.state == .on)
        let size = NSSize(width: button.bounds.width + 8, height: button.bounds.height + 8)
        func drawButton() -> NSBitmapImageRep {
            drawImage(size: size, appearance: button.effectiveAppearance) { graphics in
                graphics.cgContext.translateBy(x: 4, y: 4)
                button.draw(button.bounds)
            }
        }
        let selected = drawButton()
        button.state = .off
        let plain = drawButton()
        button.state = .on
        let body = NSRect(origin: NSPoint(x: 4, y: 4), size: button.bounds.size)
        precondition(regionPixels(selected, body) != regionPixels(plain, body), "The selection pill must be visible")
        for x in [0, body.maxX] {
            let margin = NSRect(x: x, y: 0, width: 4, height: size.height)
            precondition(regionPixels(selected, margin) == regionPixels(plain, margin),
                         "The selection pill painted outside the button bounds")
        }
    }

    private static func pump(until condition: () -> Bool, line: UInt = #line) async {
        let end = Date() + 5
        while !condition(), Date() < end {
            pumpAppKit()
            await Task.yield()
        }
        precondition(condition(), "Timed out waiting for AppKit", line: line)
    }

    private static func pumpAppKit() {
        while let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        RunLoop.current.run(until: Date() + 0.025)
    }

    private static func save(_ image: NSBitmapImageRep, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["DOCKSIDE_V07_RENDER_DIR"] else { return }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try image.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private static func render(_ view: NSView, scale: Int = 2, background: Bool = true,
                               draw: (() -> Void)? = nil) -> NSBitmapImageRep {
        // A render shows the settled view, never a transition frame.
        (view as? UsageOverlayView)?.transition.cancel()
        (view as? StatsOverlayView)?.transition.cancel()
        view.layoutSubtreeIfNeeded()
        let appearance = view.appearance ?? view.effectiveAppearance
        return drawImage(size: view.bounds.size, scale: scale, appearance: appearance,
                         flipped: draw != nil && view.isFlipped) { graphics in
            if background {
                DocksidePalette(appearance).plate.setFill()
                view.bounds.fill()
            }
            if let draw { draw() }
            else { view.displayIgnoringOpacity(view.bounds, in: graphics) }
        }
    }

    private static func drawImage(size: NSSize, scale: Int = 2, appearance: NSAppearance, flipped: Bool = false,
                                  _ draw: (NSGraphicsContext) -> Void) -> NSBitmapImageRep {
        let width = Int(size.width.rounded(.up))
        let height = Int(size.height.rounded(.up))
        let context = CGContext(data: nil, width: width * scale, height: height * scale,
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        if flipped {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
        }
        let graphics = NSGraphicsContext(cgContext: context, flipped: flipped)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        appearance.performAsCurrentDrawingAppearance { draw(graphics) }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSBitmapImageRep(cgImage: context.makeImage()!)
        image.size = NSSize(width: width, height: height)
        return image
    }

    /// The pixels of a span in points, clamped to the image so a region wider than the image reads only what exists.
    private static func pixelRange(_ low: CGFloat, _ high: CGFloat, scale: CGFloat, limit: Int) -> Range<Int> {
        let start = min(limit, max(0, Int((low * scale).rounded())))
        let end = min(limit, max(start, Int((high * scale).rounded())))
        return start..<end
    }

    /// Columns (in points) holding pixels that differ from the region's top left corner.
    private static func inkColumns(_ image: NSBitmapImageRep, _ region: NSRect) -> [CGFloat] {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let x = pixelRange(region.minX, region.maxX, scale: scale, limit: image.pixelsWide)
        let y = pixelRange(region.minY, region.maxY, scale: scale, limit: image.pixelsHigh)
        guard let top = y.first, let left = x.first else { return [] }
        var background = [Int](repeating: 0, count: 4)
        image.getPixel(&background, atX: left, y: top)
        var rgba = [Int](repeating: 0, count: 4)
        return x.filter { column in
            y.contains { row in
                image.getPixel(&rgba, atX: column, y: row)
                return zip(rgba, background).contains { abs($0 - $1) > 40 }
            }
        }.map { CGFloat($0) / scale }
    }

    private static func inkBounds(_ image: NSBitmapImageRep, _ region: NSRect) -> (minX: CGFloat, maxX: CGFloat)? {
        let columns = inkColumns(image, region)
        guard let first = columns.first, let last = columns.last else { return nil }
        return (first, last + 1 / (CGFloat(image.pixelsWide) / image.size.width))
    }

    /// Pixel values in a crop measured from the top left in points.
    private static func regionPixels(_ image: NSBitmapImageRep, _ region: NSRect) -> [UInt32] {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let x = pixelRange(region.minX, region.maxX, scale: scale, limit: image.pixelsWide)
        let y = pixelRange(region.minY, region.maxY, scale: scale, limit: image.pixelsHigh)
        var rgba = [Int](repeating: 0, count: 4)
        return y.flatMap { row in
            x.map { column in
                image.getPixel(&rgba, atX: column, y: row)
                return rgba.reduce(0) { ($0 << 8) | UInt32($1) }
            }
        }
    }

    private static func matches(_ expected: NSColor, _ pixel: NSColor, tolerance: CGFloat) -> Bool {
        guard let expected = expected.usingColorSpace(.sRGB), let pixel = pixel.usingColorSpace(.sRGB) else { return false }
        return pixel.alphaComponent > 0.8 && abs(expected.redComponent - pixel.redComponent) < tolerance
            && abs(expected.greenComponent - pixel.greenComponent) < tolerance
            && abs(expected.blueComponent - pixel.blueComponent) < tolerance
    }

    private static func isRed(_ color: NSColor) -> Bool {
        guard let color = color.usingColorSpace(.sRGB) else { return false }
        return isRed(color.redComponent, color.greenComponent, color.blueComponent)
    }

    private static func isRed(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> Bool {
        let spread = red - min(green, blue)
        guard red >= max(green, blue), spread > 0.20 * red else { return false }
        let hue = (green - blue) / (6 * spread)
        // Leave room for 8-bit blending around Claude's approved orange while still catching magenta-red.
        return hue > -0.105 && hue < 0.025
    }

    /// `minimumChroma` 60 ignores the low-chroma tint of a translucent Claude-orange chart fill over the plate and
    /// still catches any saturated red bar, line, chip or pill.
    private static func firstRedPixel(_ image: NSBitmapImageRep, minimumChroma: Int = 32) -> (x: Int, y: Int, rgba: [Int])? {
        var rgba = [Int](repeating: 0, count: 4)
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                image.getPixel(&rgba, atX: x, y: y)
                // Low-chroma antialiasing can shift the apparent hue of Claude orange near a neutral edge.
                let chroma = rgba[0] - min(rgba[1], rgba[2])
                if rgba[3] > 204, chroma >= minimumChroma, isRed(CGFloat(rgba[0]), CGFloat(rgba[1]), CGFloat(rgba[2])) {
                    return (x, y, rgba)
                }
            }
        }
        return nil
    }

    private static func hasColor(_ color: NSColor, in image: NSBitmapImageRep, region: NSRect? = nil,
                                 tolerance: CGFloat = 0.04) -> Bool {
        guard let expected = color.usingColorSpace(.sRGB) else { return false }
        var rgba = [Int](repeating: 0, count: 4)
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let rows = region.map { pixelRange($0.minY, $0.maxY, scale: scale, limit: image.pixelsHigh) } ?? 0..<image.pixelsHigh
        let columns = region.map { pixelRange($0.minX, $0.maxX, scale: scale, limit: image.pixelsWide) } ?? 0..<image.pixelsWide
        for y in rows {
            for x in columns {
                image.getPixel(&rgba, atX: x, y: y)
                if rgba[3] > 204, abs(CGFloat(rgba[0]) / 255 - expected.redComponent) < tolerance,
                   abs(CGFloat(rgba[1]) / 255 - expected.greenComponent) < tolerance,
                   abs(CGFloat(rgba[2]) / 255 - expected.blueComponent) < tolerance { return true }
            }
        }
        return false
    }

}
