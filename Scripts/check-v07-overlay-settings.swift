import AppKit

extension BubblePanel {
    fileprivate var usageOverlay: HoverCardPanel { hoverCard }
    fileprivate func speedSamples(at now: Date) -> [MinuteSamples<Double?>.Sample] { sparkHistory.samples(at: now) }
}

extension SystemStatsView {
    fileprivate var statsOverlay: StatsHoverPanel { hoverPanel }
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

    private static func usage(at now: Date) -> [UsageReading] {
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
                                    isWeekly: true, bankedResets: resets, isAnthropicFeedAccount: anthropic)
            var readings = [week]
            if index < 4 {
                readings.append(UsageReading(label: name + " 5h", provider: provider, duration: 5 * 3600,
                                             used: 37, resetsAt: now + 2 * 3600, observedAt: now,
                                             stateIsOK: true, account: name, isAnthropicFeedAccount: anthropic))
            }
            if anthropic {
                readings.append(UsageReading(label: name + " Fable", provider: provider, duration: 7 * 86400,
                                             used: 18, resetsAt: date, observedAt: now, stateIsOK: true,
                                             hoverOnly: true, account: name, isAnthropicFeedAccount: true))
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
    /// an offline Spark says "offline" alone with no "tok/s".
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
            let live = cell(busy, dark: dark)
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
        precondition(samples.compactMap(\.value) == [12, 13, 14, 15]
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
        precondition(card.bounds.width == 476, "\(card.bounds.width)")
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
        precondition(panel.speedSamples(at: now).map(\.value) == [41.8, nil, nil, nil],
                     "Three idle replies with untimestamped cached speed must add three chart gaps")
        precondition((card.accessibilityValue() as? String)?.contains("41.8 tokens per second last") == true)
        precondition(inkBounds(render(card), speedRow).map { $0.maxX - $0.minX } == cached.maxX - cached.minX,
                     "The idle Spark card must still render its cached speed")

        panel.updateSpark(status("""
            {"reachable":false,"models":["Sample Model"],"running":0,"waiting":0,"lanes_total":6,"checked_at":"\(time)"}
            """), at: now)
        card.frame.size = card.fit(maxWidth: 476)
        precondition((inkBounds(render(card), speedRow).map { $0.maxX - $0.minX } ?? 0) < 40,
                     "With no cached speed the Spark shows only a placeholder")

        // A long model name shortens before the occupancy text does.
        let long = status("""
            {"reachable":true,"models":["\(String(repeating: "sample-model-name-", count: 6))"],"tps":41.8,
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
            usagePanel.place(leftOf: settings.enabled(.aiUsage) ? dock : nil)
            stats.setSettings(settings)
            stats.setTemperatureUnit(settings.unit)
            stats.setTheme(settings.theme)
            strip.setSettings(settings)
        }, loginEnabled: { simulatedLogin }, onLogin: { simulatedLogin = $0; return true })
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
        let align = descendants(content).compactMap { $0 as? NSPopUpButton }.first!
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

        buttonNamed("Accounts & Feed").performClick(nil)
        func field(_ label: String) -> NSTextField {
            descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }!
        }
        await pump(until: { NSApp.keyWindow === window })
        verifySettingsShortcuts(window, field: field("Usage Feed URL"))
        precondition(!window.isVisible)
        controller.open()
        let url = field("Usage Feed URL")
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
        stats.setStage(.normal, location: nil)
        precondition(refresh?.isValid == false && filteredRefresh?.isValid == false
                     && stats.topAppsRefresh == nil && !overlay.isVisible)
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

    private static func firstRedPixel(_ image: NSBitmapImageRep) -> (x: Int, y: Int, rgba: [Int])? {
        var rgba = [Int](repeating: 0, count: 4)
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                image.getPixel(&rgba, atX: x, y: y)
                // Low-chroma antialiasing can shift the apparent hue of Claude orange near a neutral edge.
                let chroma = rgba[0] - min(rgba[1], rgba[2])
                if rgba[3] > 204, chroma >= 32, isRed(CGFloat(rgba[0]), CGFloat(rgba[1]), CGFloat(rgba[2])) {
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
