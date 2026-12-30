import AppKit

@MainActor
final class BubblePanel: NSPanel {
    static let dockGap: CGFloat = 8
    // Picked to match the corner curvature of the 58-point Tahoe Dock plate.
    static let dockPlateCornerRadius: CGFloat = 15
    fileprivate static let compactWidthCap: CGFloat = 216
    fileprivate static let compactCellWidth: CGFloat = 46
    fileprivate static let compactSparkGap: CGFloat = 8
    fileprivate static let compactSparkWidth = compactCellWidth + compactSparkGap
    fileprivate static let pinchedSparkWidth: CGFloat = 12
    // Dark-mode Dock plate calibration: black tint over regular glass.
    static let tintAlpha: CGFloat = 0.55
    // Measured black veil compensating for NSGlassEffectView's brighter black tint.
    static let darkGlassVeilAlpha: CGFloat = 0.70
    // A one-point inner rim, tuned against the Dock's lighter plate edge.
    static let glassRimAlpha: CGFloat = 0.22

    /// One account's readings: its five-hour window above its weekly (or only) window.
    struct UsageGroup {
        let name: String
        let provider: UsageReading.Provider
        /// The feed's own account key, which names the account's saved weekly history.
        let key: String
        var fiveHour: UsageReading?
        var weekly: UsageReading?
        var fable: UsageReading?

        /// The reading that stands for the account when only one fits.
        var lead: UsageReading? { weekly ?? fiveHour }
        var readings: [UsageReading] { [fiveHour, weekly, fable].compactMap { $0 } }

        /// The feed's optional verdict, machine split and draw guard for the account.
        var telemetry: AccountTelemetry? { readings.lazy.compactMap(\.telemetry).first }

        /// The weekly reading to show, or nil when the account is five-hour-only: it has no weekly window,
        /// or its weekly reading is empty while the five-hour one is live.
        func displayedWeekly(at now: Date) -> UsageReading? {
            weekly?.share(at: now) == nil && fiveHour?.share(at: now) != nil ? nil : weekly
        }

        func markerColor(_ palette: DocksidePalette) -> NSColor {
            iconTint(palette) ?? palette.provider(barProvider)
        }

        var icon: AccountIcon? {
            switch provider {
            case .claude: return .claude
            case .codex: return .codex
            case .gemini: return .antigravity
            case .grok, .deepseek, .openrouter: return nil
            case .feed: return lead?.isAnthropicFeedAccount == true ? .claude : nil
            }
        }

        /// The provider whose service color fills the account's bars; every Anthropic seat uses Claude's.
        var barProvider: UsageReading.Provider { lead?.barProvider ?? provider }

        /// A seat keeps its own color on the Claude icon; the main Claude account keeps the icon's own orange.
        func iconTint(_ palette: DocksidePalette) -> NSColor? {
            guard case .feed(let hex) = provider, icon == .claude, feedColor(hex) != nil else { return nil }
            return palette.provider(provider)
        }
    }

    enum AccountIcon: String, CaseIterable {
        case claude, codex, antigravity, spark

        static let height: CGFloat = 13
        static let topInset: CGFloat = 4

        static let images: [Self: NSImage] = Dictionary(uniqueKeysWithValues: allCases.compactMap { icon in
            let fileExtension = icon == .claude ? "svg" : "png"
            #if SWIFT_PACKAGE
            let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
            #else
            let bundle = Bundle.main
            #endif
            let url = bundle.url(forResource: icon.rawValue, withExtension: fileExtension, subdirectory: "AccountIcons")
            return url.flatMap { NSImage(contentsOf: $0) }.map { (icon, $0) }
        })
    }

    /// Draws the account's icon fitted inside `box` (left or center aligned, vertically centered) and
    /// returns the width it used, or 0 when the account has no icon.
    @discardableResult
    static func drawGroupIcon(_ group: UsageGroup, in box: NSRect, palette: DocksidePalette,
                              centered: Bool) -> CGFloat {
        guard let icon = group.icon, let image = AccountIcon.images[icon], image.size.width > 0,
              image.size.height > 0 else { return 0 }
        let aspect = image.size.width / image.size.height
        let height = min(box.height, box.width / aspect)
        let width = height * aspect
        let rect = NSRect(x: centered ? box.midX - width / 2 : box.minX, y: box.midY - height / 2,
                          width: width, height: height)
        if let tint = group.iconTint(palette) {
            SparkDrawing.drawTinted(image, in: rect, color: tint)
        } else {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                       hints: [.interpolation: NSImageInterpolation.high])
        }
        return ceil(width)
    }

    fileprivate static func baseName(_ reading: UsageReading) -> String {
        if reading.hoverOnly, reading.label.hasSuffix(" Fable") { return String(reading.label.dropLast(6)) }
        if reading.isFiveHour, reading.label.hasSuffix(" 5h") { return String(reading.label.dropLast(3)) }
        return reading.label
    }

    /// Groups the windows by account in first-appearance order.
    static func groups(_ readings: [UsageReading]) -> [UsageGroup] {
        var order: [String] = []
        var byKey: [String: UsageGroup] = [:]
        for reading in readings {
            let name = baseName(reading)
            let key = reading.account ?? name
            var group = byKey[key] ?? {
                order.append(key)
                return UsageGroup(name: name, provider: reading.provider, key: key)
            }()
            if reading.hoverOnly {
                if group.fable == nil { group.fable = reading }
            } else if reading.isFiveHour {
                if group.fiveHour == nil { group.fiveHour = reading }
            } else if group.weekly == nil {
                group.weekly = reading
            }
            byKey[key] = group
        }
        return order.compactMap { byKey[$0] }
    }

    /// Scale against the 50-point Dock the geometry is specified at.
    fileprivate static func scale(_ height: CGFloat) -> CGFloat { min(1.25, max(0.9, height / 50)) }

    /// Scale against the 50-point Dock the normal cell geometry is specified at.
    static func normalScale(_ height: CGFloat) -> CGFloat { min(1.16, height / 50) }

    static func normalLayout(height: CGFloat, count: Int)
        -> (inset: CGFloat, gap: CGFloat, columnWidth: CGFloat, width: CGFloat) {
        let s = normalScale(height)
        func half(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }
        let column = half(84 * s), inset = half(13 * s), gap = half(16 * s)
        let width = 2 * inset + CGFloat(count) * column + CGFloat(max(0, count - 1)) * gap
        return (inset, gap, column, width)
    }

    fileprivate static func normalMinimum(height: CGFloat, count: Int) -> CGFloat {
        normalLayout(height: height, count: count).width
    }

    fileprivate static func compactMinimum(count: Int) -> CGFloat {
        16 + 40 * CGFloat(count) + 6 * CGFloat(max(0, count - 1))
    }

    fileprivate static func compactMeterLayout(available: CGFloat, count: Int)
        -> (inset: CGFloat, gap: CGFloat, meterWidth: CGFloat, width: CGFloat)? {
        guard count > 0, available >= compactMinimum(count: count) else { return nil }
        let inset: CGFloat = 8
        let cap = max(compactWidthCap, 2 * inset + CGFloat(count) * compactCellWidth + CGFloat(count - 1) * 8)
        let width = min(cap, available)
        let gap = min(8, max(6, (width - compactMinimum(count: count)) / CGFloat(max(1, count - 1)) + 6))
        return (inset, gap, (width - 2 * inset - gap * CGFloat(count - 1)) / CGFloat(count), width)
    }

    /// Compact stacks under each account: the footprint every cell shares, and how a pair splits it.
    /// A single window fills the whole span. Pace ticks reach one point past each stack edge.
    fileprivate static func compactStackLayout(meterWidth: CGFloat)
        -> (span: CGFloat, gap: CGFloat, fiveHour: CGFloat, weekly: CGFloat) {
        let span = min(36, (meterWidth * 0.7).rounded())
        let gap: CGFloat = 4
        let fiveHour = max(6, ((span - gap) * 0.25).rounded())
        return (span, gap, fiveHour, span - gap - fiveHour)
    }

    fileprivate static func barsWidth(count: Int) -> CGFloat { 10 + 12 * CGFloat(count) }

    static func stage(available: CGFloat, previous: DockStage?, height: CGFloat, readings: [UsageReading],
                      hasSpark: Bool = false)
        -> DockStage {
        let accounts = groups(readings).count
        let count = max(1, accounts)
        let appendsSpark = hasSpark && accounts > 0
        let pinchedExtra = appendsSpark ? pinchedSparkWidth : 0
        return DockStage.fitting(available, previous: previous, requirements: [
            (.normal, normalMinimum(height: height, count: max(1, accounts + (hasSpark ? 1 : 0)))),
            (.compact, compactMinimum(count: count) + (appendsSpark ? compactSparkWidth : 0)),
            (.pinchedPlus, barsWidth(count: count) + 45 + pinchedExtra),
            (.pinched, 48 + pinchedExtra), (.micro, 28)
        ])
    }

    static func placement(at location: DockLocation, previous: DockStage?, readings: [UsageReading],
                          hasSpark: Bool = false, alignment: DockAlignment = .beside)
        -> (stage: DockStage, frame: NSRect) {
        let height = location.snapped(location.frame.height)
        let end = location.snapped(location.frame.minX - dockGap)
        let available = end - location.snapped(location.screenFrame.minX + 4)
        let next = stage(available: available, previous: previous, height: height, readings: readings, hasSpark: hasSpark)
        let accounts = groups(readings).count
        let count = max(1, accounts)
        let appendsSpark = hasSpark && accounts > 0
        let pinchedExtra = appendsSpark ? pinchedSparkWidth : 0
        let width: CGFloat
        switch next {
        case .normal:
            width = normalMinimum(height: height, count: max(1, accounts + (hasSpark ? 1 : 0)))
        case .compact:
            let extra = appendsSpark ? compactSparkWidth : 0
            if hasSpark && accounts == 0 {
                width = min(available, 16 + compactCellWidth)
            } else {
                width = (compactMeterLayout(available: available - extra, count: count)?.width ?? available - extra) + extra
            }
        case .pinchedPlus:
            width = barsWidth(count: count) + 45 + pinchedExtra
        case .pinched:
            width = max(48 + pinchedExtra, min(barsWidth(count: count) + pinchedExtra, (available / 4).rounded(.down) * 4))
        case .micro: width = 24
        case .pinchedStatsOnly, .hidden: width = 0
        }
        let snappedWidth = location.snapped(width)
        let free = max(0, available - snappedWidth)
        let x = location.snapped(end - snappedWidth - (alignment == .centered ? free / 2 : 0))
        return (next, NSRect(x: x, y: location.snapped(location.plateY),
                             width: snappedWidth, height: height))
    }

    private let bubbleView = BubbleView()
    private let hoverCard = HoverCardPanel()
    private var alignment = DockAlignment.beside
    /// Holds the longest Spark History window (2 hours) at a burst plus gap every 15 seconds (960 entries), with headroom.
    private var sparkHistory = MinuteSamples<SparkPoint?>(capacity: 1200)
    /// Minimum separation between a plotted burst and its trailing idle break (above `sparkScrub`'s 1 ms slop).
    private static let burstGapMargin: TimeInterval = 0.01
    private var sparkLanes = 0
    private var sparkHistoryMinutes = DocksideSettings.sparkHistoryDefault
    /// Where the pointer is; replaced in checks that cannot move the real one.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    /// The pointer position when the zoom last changed; a pointer that has not moved since is not leaving.
    private var zoomPointer: NSPoint?
    var onOpenSparkSettings: (() -> Void)?
    let usageHistory: UsageHistory
    private var historyFeed: String?
    private var historyClaudeOrganizationID: String?
    private var lastSparkSampleTime: Date?
    /// The endpoint and measurement the plotted samples came from; a change in either starts the chart over.
    private var sparkSource: String?
    private var sparkMeasurement: SparkStatus.Measurement?
    private var sparkSpeedSource: SparkStatus.SpeedSource?
    /// True once Ladder has reported a server-computed average on the current series, so a complete explicit
    /// telemetry reset (same-mode counter engine switch) clears the retained chart.
    private var sparkHadServerAverage = false
    /// The models the plotted samples came from; a different set starts the chart over.
    private var sparkModels: Set<String>?
    /// Original timestamps of accepted live readings and completed bursts, so clock-skewed live readings are never
    /// double-counted as bursts and out-of-order bursts never drop or double-plot.
    private var acceptedSparkReadingTimes: Set<Date> = []
    /// Plotted timestamps of completed bursts, so a second delayed burst landing after an earlier burst restores
    /// the idle break between them.
    private var sparkBurstTimes: Set<Date> = []
    /// Gaps timed by when this Mac noticed (a failed or old poll), not by a reading of Spark.
    private var sparkSyntheticGaps: Set<Date> = []
    private var closeTimer: Timer?
    private var location: DockLocation?
    private var stage: DockStage?
    private var readings: [UsageReading] = []
    /// The bubble row and compact view leave out the hover-only rows.
    private var bubbleReadings: [UsageReading] = []
    private var spark: SparkStatus?
    private var sparkStaleTimer: Timer?
    private var theme: DocksideTheme = .material
    private var openTimer: Timer?
    private var usageDisplayTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var glassSettingsTimer: Timer?
    var onGlassAppearanceRefresh: (() -> Void)?

    init(usageHistory: UsageHistory? = nil) {
        self.usageHistory = usageHistory ?? UsageHistory()
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = bubbleView
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = theme == .material
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        hoverCard.onHover = { [weak self] in self?.hoverCardChanged($0) }
        hoverCard.onZoomChange = { [weak self] in self?.hoverCardZoomChanged() }
        hoverCard.card.onOpenSettings = { [weak self] in self?.onOpenSparkSettings?() }
        bubbleView.onHover = { [weak self] inside in self?.bubbleHoverChanged(inside) }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshGlassAppearance() } }
        orderOut(nil)
    }

    /// `feed` names where the readings came from (the usage feed URL, or nil for this Mac's own pollers);
    /// `claudeOrganizationID` is the organization the Claude account follows. The saved history is bound to a
    /// hash of both.
    func update(_ readings: [UsageReading], feed: String? = nil, claudeOrganizationID: String? = nil) {
        self.readings = readings
        bubbleReadings = readings.filter { !$0.hoverOnly }
        historyFeed = feed
        historyClaudeOrganizationID = claudeOrganizationID
        recordHistory(readings)
        updateContents()
    }

    private func recordHistory(_ readings: [UsageReading], at now: Date = Date()) {
        for group in Self.groups(readings) {
            for (fable, reading) in [(false, group.weekly), (true, group.fable)] {
                guard let reading, reading.isCurrent(at: now), let used = reading.used, let reset = reading.resetsAt,
                      let duration = reading.duration else { continue }
                let source = UsageHistory.sourceID(historyFeed, fromFeed: reading.usesFeedHistory, account: group.key,
                                                   claudeOrganizationID: historyClaudeOrganizationID)
                usageHistory.record(account: group.key, fable: fable, used: used, resetsAt: reset, duration: duration,
                                    source: source, at: now)
                if let series = reading.series, !series.isEmpty {
                    usageHistory.mergeSeries(account: group.key, fable: fable, points: series, resetsAt: reset,
                                             duration: duration, source: source, at: now)
                }
            }
        }
        usageHistory.prune(now: now)
    }

    func updateSpark(_ status: SparkStatus?, at now: Date = Date()) {
        if let status {
            let measurement = status.measurement(at: now)
            if status.source != sparkSource
                || (measurement != nil && sparkMeasurement != nil && measurement != sparkMeasurement) {
                clearSparkSeries()
            }
            if status.source != sparkSource {
                sparkModels = nil
                sparkSpeedSource = nil
            }
            if let source = status.speedSourceIdentity {
                if let sparkSpeedSource, sparkSpeedSource != source { clearSparkSeries() }
                sparkSpeedSource = source
            }
            let models = status.modelIdentity
            if !models.isEmpty {
                if let sparkModels, sparkModels != models { clearSparkSeries() }
                sparkModels = models
            }
            if sparkHadServerAverage, status.isExplicitTelemetryReset(at: now) { clearSparkSeries() }
            if status.hasServerAverage { sparkHadServerAverage = true }
            sparkSource = status.source
            sparkMeasurement = measurement ?? sparkMeasurement
            // Only live decoding, live prefill and completed bursts are plotted, each once; the rest is a break.
            if let point = status.chartPoint(at: now) {
                let read = status.readAt ?? now
                if lastSparkSampleTime.map({ read > $0 }) ?? true,
                   !acceptedSparkReadingTimes.contains(read),
                   plotSparkSample(point, at: min(now, read)) {
                    lastSparkSampleTime = read
                    acceptedSparkReadingTimes.insert(read)
                }
            } else {
                // A burst that ran between two polls goes in chronologically before its idle break.
                var burst: Date?
                if let recent = status.recentChartPoint(at: now),
                   !acceptedSparkReadingTimes.contains(recent.at) {
                    let at = min(now.addingTimeInterval(-Self.burstGapMargin), recent.at)
                    if plotSparkBurst(recent.point, at: at) {
                        burst = at
                        acceptedSparkReadingTimes.insert(recent.at)
                    }
                }
                markSparkGap(status, at: now, after: burst)
                if let burst { ensureBurstBreaks(around: burst, now: now) }
            }
        } else {
            clearSparkSeries()
            sparkSource = nil
            sparkModels = nil
            sparkSpeedSource = nil
        }
        let longest = TimeInterval((DocksideSettings.sparkHistoryRange.upperBound) * 60)
        sparkSyntheticGaps = sparkSyntheticGaps.filter { now.timeIntervalSince($0) <= longest }
        acceptedSparkReadingTimes = acceptedSparkReadingTimes.filter { now.timeIntervalSince($0) <= longest }
        sparkBurstTimes = sparkBurstTimes.filter { now.timeIntervalSince($0) <= longest }
        spark = status
        scheduleSparkRefresh()
        updateContents(at: now)
    }

    private func clearSparkSeries() {
        sparkHistory.removeAll()
        lastSparkSampleTime = nil
        acceptedSparkReadingTimes = []
        sparkBurstTimes = []
        sparkMeasurement = nil
        sparkHadServerAverage = false
        sparkSyntheticGaps = []
    }

    /// Every reading with neither decoding nor prefill marks a gap, the first one included, so neither the line nor the tooltip
    /// reaches across it. It is timed by its own reading when that is recent, so the next plotted one still lands after it.
    /// The break after a burst plotted by the same reply always lands after it, even when the reading's time does not.
    private func markSparkGap(_ status: SparkStatus, at now: Date, after burst: Date? = nil) {
        let readAt = status.hasActiveDecodeFields ? status.readAt : status.checkedAt
        let own = status.reachable && !status.isStale(at: now)
            ? readAt.flatMap { SparkStatus.speedSampleAge.contains(now.timeIntervalSince($0)) ? $0 : nil } : nil
        let read = min(now, own ?? now)
        let at = burst.map { min(now, max(read, $0.addingTimeInterval(Self.burstGapMargin))) } ?? read
        if sparkHistory.insert(nil, at: at) {
            if own == nil { sparkSyntheticGaps.insert(at) }
        } else if sparkHistory.sample(at: at)?.value != nil {
            let afterCollision = min(now, at.addingTimeInterval(Self.burstGapMargin))
            if afterCollision > at, sparkHistory.insert(nil, at: afterCollision), own == nil {
                sparkSyntheticGaps.insert(afterCollision)
            }
        }
    }

    /// Inserts a completed burst chronologically while preserving surrounding idle gaps. If an idle gap already sits
    /// at `at`, the burst takes that slot (`ensureBurstBreaks` restores separation after `markSparkGap` runs).
    private func plotSparkBurst(_ point: SparkPoint, at: Date) -> Bool {
        var replacedGap = false
        let inserted = sparkHistory.insert(point, at: at) { existing in
            if existing == nil { replacedGap = true; return true }
            return false
        }
        if inserted {
            if replacedGap { sparkSyntheticGaps.remove(at) }
            sparkBurstTimes.insert(at)
        }
        return inserted
    }

    /// Ensures a newly inserted completed burst never connects directly to an adjacent completed burst before it or
    /// any plotted reading after it without an idle break.
    private func ensureBurstBreaks(around burst: Date, now: Date) {
        if let preceding = sparkHistory.previousSample(before: burst), preceding.value != nil,
           sparkBurstTimes.contains(preceding.at) {
            let desired = preceding.at.addingTimeInterval(Self.burstGapMargin)
            let gapAt = desired < burst ? desired : preceding.at.addingTimeInterval(burst.timeIntervalSince(preceding.at) / 2)
            if gapAt > preceding.at, gapAt < burst { _ = sparkHistory.insert(nil, at: gapAt) }
        }
        if let following = sparkHistory.nextSample(after: burst), following.value != nil {
            let ceiling = min(now, following.at)
            let desired = burst.addingTimeInterval(Self.burstGapMargin)
            let gapAt = desired < ceiling ? desired : burst.addingTimeInterval(ceiling.timeIntervalSince(burst) / 2)
            if gapAt > burst, gapAt < ceiling { _ = sparkHistory.insert(nil, at: gapAt) }
        }
    }

    /// Adds a plotted sample. A reading taken just before a failed poll was noticed belongs after that break, not
    /// lost behind it, so this Mac's own gap moves to between the two samples.
    private func plotSparkSample(_ point: SparkPoint, at: Date) -> Bool {
        var displaced: [Date] = []
        while let last = sparkHistory.last, last.value == nil, last.at >= at, sparkSyntheticGaps.contains(last.at) {
            sparkSyntheticGaps.remove(last.at)
            displaced.append(last.at)
            sparkHistory.removeLast()
        }
        if !displaced.isEmpty {
            let previous = sparkHistory.last?.at
            // Nothing newer than what is plotted: put the gaps back.
            if let previous, at <= previous {
                for gap in displaced.reversed() where sparkHistory.append(nil, at: gap, replacingLast: false) {
                    sparkSyntheticGaps.insert(gap)
                }
                return false
            }
            let gap = previous.map { $0.addingTimeInterval(at.timeIntervalSince($0) / 2) } ?? at.addingTimeInterval(-1)
            if sparkHistory.append(nil, at: gap, replacingLast: false) { sparkSyntheticGaps.insert(gap) }
        }
        return sparkHistory.append(point, at: at, replacingLast: false)
    }

    /// The Spark as it is on screen now: a reading past its freshness window shows no busy lanes and no queue on
    /// every surface (bubble, overview and zoom).
    private var liveSpark: SparkStatus? { spark?.normalized(at: Date()) }

    /// The next moment what is on screen changes without a poll: a reading going old or offline, and, while a Spark
    /// surface is visible, a displayed age ticking over or a sample leaving the chart's window.
    private func nextSparkRefresh(after now: Date) -> Date? {
        guard let spark else { return nil }
        var boundaries: [Date?] = []
        if spark.reachable {
            boundaries += [spark.readAt?.addingTimeInterval(SparkStatus.speedSampleAge.upperBound), spark.staleAt]
        }
        if isVisible || hoverCard.isVisible {
            let shown = spark.normalized(at: now)
            let samples = sparkSamples(at: now)
            let window = TimeInterval(sparkHistoryMinutes * 60)
            boundaries.append(samples.first { $0.value != nil }.map { $0.at.addingTimeInterval(window) })
            let summary = plottedSparkSummary(at: now)
            var ages = [shown.headline(plottedAverage: summary?.average, plottedAt: summary?.at).flatMap {
                shown.ageDate(of: $0, at: now)
            }]
            // The hover card also dates the last decode.
            if hoverCard.isVisible, !shown.isLiveDecoding(at: now) { ages.append(shown.lastActiveAt) }
            boundaries += ages.map { date in date.map { SparkStatus.nextAgeChange(of: $0, after: now) } }
            // The idle duration and the hover card's "Checked" label keep counting minutes past the first hour.
            let minutes = [shown.idleSince, hoverCard.isVisible ? shown.checkedAt : nil]
            boundaries += minutes.map { date in date.map { SparkStatus.nextMinuteChange(of: $0, after: now) } }
        }
        return boundaries.compactMap { $0 }.filter { $0 > now }.min()
    }

    private func scheduleSparkRefresh() {
        sparkStaleTimer?.invalidate()
        sparkStaleTimer = nil
        let now = Date()
        guard let boundary = nextSparkRefresh(after: now) else { return }
        let delay = boundary.timeIntervalSince(now) + 0.25
        sparkStaleTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sparkStaleTimer = nil
                // Recomputes the fallback average, every age and the accessibility values.
                self.updateContents()
                self.scheduleSparkRefresh()
            }
        }
    }

    /// The Spark Lanes (0 is Auto) and Spark History (minutes) settings.
    func setSparkDisplay(lanes: Int, historyMinutes: Int) {
        let minutes = DocksideSettings.snapHistory(historyMinutes)
        guard lanes != sparkLanes || minutes != sparkHistoryMinutes else { return }
        sparkLanes = lanes
        sparkHistoryMinutes = minutes
        bubbleView.setSparkLanes(lanes)
        hoverCard.card.sparkLanes = lanes
        hoverCard.card.sparkMinutes = minutes
        bubbleView.setSparkMinutes(minutes)
        updateContents()
        scheduleSparkRefresh()
    }

    /// The lanes the Spark reports, for Settings' Auto label.
    var sparkReportedLanes: Int? { spark.map(\.lanesTotal) }

    private func sparkSamples(at now: Date = Date()) -> [SparkSample] {
        sparkHistory.samples(at: now, window: TimeInterval(sparkHistoryMinutes * 60))
    }

    private func plottedSparkSummary(at now: Date = Date()) -> (average: Double, at: Date)? {
        let valid = sparkSamples(at: now).compactMap { sample -> (at: Date, value: Double)? in
            guard let value = sample.value?.decode, value.isFinite, value > 0 else { return nil }
            return (sample.at, value)
        }
        guard let latest = valid.last?.at else { return nil }
        return (valid.map(\.value).reduce(0, +) / Double(valid.count), latest)
    }

    func setAlignment(_ alignment: DockAlignment) {
        guard self.alignment != alignment else { return }
        self.alignment = alignment
        if let location { place(leftOf: location) }
    }

    private func updateContents(at now: Date = Date()) {
        let sparkNow = spark?.normalized(at: now)
        let samples = sparkSamples(at: now)
        let summary = plottedSparkSummary(at: now)
        bubbleView.update(bubbleReadings, spark: sparkNow, sparkAverage: summary?.average, sparkAverageAt: summary?.at)
        hoverCard.update(readings, spark: sparkNow, sparkSamples: samples, history: usageHistory,
                         feed: historyFeed, claudeOrganizationID: historyClaudeOrganizationID)
        if let location {
            let previousFrame = frame
            place(leftOf: location)
            if frame == previousFrame, hoverCard.isVisible { placeHoverCard(at: location) }
        }
        scheduleUsageDisplayRefresh()
    }

    func setTheme(_ theme: DocksideTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        hasShadow = theme == .material
        bubbleView.setTheme(theme)
        hoverCard.setTheme(theme)
        glassSettingsTimer?.invalidate()
        glassSettingsTimer = nil
        if theme.usesGlass {
            // Poll only while a glass theme is selected.
            glassSettingsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshGlassAppearance() }
            }
        }
    }

    func stop() {
        location = nil
        hideHoverCard()
        sparkStaleTimer?.invalidate()
        sparkStaleTimer = nil
        usageDisplayTimer?.invalidate()
        usageDisplayTimer = nil
        orderOut(nil)
        glassSettingsTimer?.invalidate()
        glassSettingsTimer = nil
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        accessibilityObserver = nil
    }

    func place(leftOf location: DockLocation?) {
        guard let location, location.orientation == .bottom else {
            self.location = nil
            orderOut(nil)
            return
        }
        let screenChanged = self.location.map {
            $0.screenFrame != location.screenFrame || $0.backingScale != location.backingScale
        } ?? false
        self.location = location
        let (next, plate) = Self.placement(at: location, previous: screenChanged ? nil : stage,
                                          readings: bubbleReadings, hasSpark: spark != nil, alignment: alignment)
        let changedStage = stage != next
        stage = next
        if changedStage { bubbleView.setStage(next) }
        guard plate.width > 0 else { orderOut(nil); return }
        let changedFrame = frame != plate
        if changedFrame { setFrame(plate, display: true) }
        if !isVisible {
            orderFrontRegardless()
            refreshUsageDisplay()
            scheduleSparkRefresh()
        }
        if hoverCard.isVisible, changedFrame || changedStage || screenChanged { placeHoverCard(at: location) }
    }

    override func orderOut(_ sender: Any?) {
        usageDisplayTimer?.invalidate()
        usageDisplayTimer = nil
        hideHoverCard()
        super.orderOut(sender)
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .rightMouseDown, let contentView else { return super.sendEvent(event) }
        DocksideContextMenu.popUp(with: event, for: contentView)
    }

    override func mouseDown(with event: NSEvent) {}
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func scheduleUsageDisplayRefresh() {
        usageDisplayTimer?.invalidate()
        usageDisplayTimer = nil
        guard isVisible else { return }
        let now = Date()
        let windowRefresh = readings.filter { $0.isCurrent(at: now) }.compactMap(\.resetsAt).min()
            .map { min(60, $0.timeIntervalSince(now)) }
        let bankedExpiry = readings.lazy.flatMap { $0.bankedResets ?? [] }.map(\.expiresAt)
            .filter { $0 > now }.min()?.timeIntervalSince(now)
        guard let interval = [windowRefresh, bankedExpiry].compactMap({ $0 }).min() else { return }
        usageDisplayTimer = Timer.scheduledTimer(withTimeInterval: interval,
                                                 repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUsageDisplay() }
        }
    }

    private func refreshUsageDisplay() {
        bubbleView.refreshUsageDisplay()
        if hoverCard.isVisible, let location {
            hoverCard.update(readings, spark: liveSpark, sparkSamples: sparkSamples(), history: usageHistory,
                             feed: historyFeed, claudeOrganizationID: historyClaudeOrganizationID)
            placeHoverCard(at: location)
        }
        scheduleUsageDisplayRefresh()
    }

    private func bubbleHoverChanged(_ inside: Bool) {
        if inside {
            closeTimer?.invalidate()
            openTimer?.invalidate()
            guard !hoverCard.isVisible else { return }
            openTimer = Timer.scheduledTimer(withTimeInterval: stage?.hoverDelay ?? 0.3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.showHoverCard() }
            }
        } else {
            openTimer?.invalidate()
            hoverCardChanged(false)
        }
    }

    private func hoverCardChanged(_ inside: Bool) {
        closeTimer?.invalidate()
        guard !inside, hoverCard.isVisible else { return }
        closeTimer = Timer.scheduledTimer(withTimeInterval: 0.24, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeHoverCardIfAway() }
        }
    }

    /// A pointer still over the card or the bubble keeps it open, as does one that has not moved since the
    /// card changed size under it; only a pointer that has really left closes it.
    private func closeHoverCardIfAway() {
        let pointer = pointerLocation()
        guard hoverCard.isVisible else { return }
        if hoverCard.frame.contains(pointer) || frame.contains(pointer) { return }
        if let zoomPointer, zoomPointer == pointer {
            closeTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.closeHoverCardIfAway() }
            }
            return
        }
        hideHoverCard()
    }

    /// The card changed size (zoom in, zoom out, or Esc). A pointer that was over the card or bubble before the
    /// resize, or one that has not moved since an earlier resize under it, keeps it open until the pointer moves; a pointer already outside, or a close already pending, is left
    /// to dismiss the card as scheduled.
    private func hoverCardZoomChanged() {
        let pointer = pointerLocation()
        let wasInside = hoverCard.frame.contains(pointer) || frame.contains(pointer) || zoomPointer == pointer
        if wasInside {
            zoomPointer = pointer
            closeTimer?.invalidate()
            closeTimer = nil
        } else {
            zoomPointer = nil
            if closeTimer?.isValid != true { hoverCardChanged(false) }
        }
        if let location { placeHoverCard(at: location) }
    }

    private func showHoverCard() {
        guard isVisible, let location else { return }
        hoverCard.update(readings, spark: liveSpark, sparkSamples: sparkSamples(), history: usageHistory,
                         feed: historyFeed, claudeOrganizationID: historyClaudeOrganizationID)
        placeHoverCard(at: location)
        hoverCard.show()
        scheduleSparkRefresh()
    }

    private func placeHoverCard(at location: DockLocation) {
        let size = hoverCard.size(maxWidth: location.screenFrame.width, maxHeight: location.hoverMaxHeight(above: frame.maxY))
        let plate = location.hoverFrame(size: size, x: frame.minX, above: frame.maxY)
        if hoverCard.frame != plate { hoverCard.setFrame(plate, display: true) }
    }

    private func hideHoverCard() {
        closeTimer?.invalidate()
        closeTimer = nil
        openTimer?.invalidate()
        openTimer = nil
        zoomPointer = nil
        hoverCard.hide()
    }

    private func refreshGlassAppearance() {
        bubbleView.refreshGlassAppearance()
        hoverCard.refreshGlassAppearance()
        onGlassAppearanceRefresh?()
    }
}

@MainActor
private final class BubbleView: NSView {
    private let meters: UsageMetersView
    private let backdrop: GlassBackdropView
    var onHover: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        let meters = UsageMetersView(frame: .zero)
        self.meters = meters
        backdrop = GlassBackdropView(contentView: meters, cornerRadius: BubblePanel.dockPlateCornerRadius)
        super.init(frame: frameRect)
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)
        setAccessibilityElement(true)
        setAccessibilityLabel("AI usage")
        addTrackingArea(NSTrackingArea(rect: .zero,
                                      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    func update(_ readings: [UsageReading], spark: SparkStatus? = nil, sparkAverage: Double? = nil,
                sparkAverageAt: Date? = nil) {
        meters.readings = readings
        meters.spark = spark
        meters.sparkAverage = sparkAverage
        meters.sparkAverageAt = sparkAverageAt
        refreshUsageDisplay()
    }

    func refreshUsageDisplay() {
        let now = Date()
        let usage = meters.readings.map { reading in
            let used = reading.isCurrent(at: now) ? reading.percentageText(at: now) + " used" : "unavailable"
            let detail = [reading.resetLine(at: now).map { "resets in \($0)" }, reading.verdictLine(at: now)]
                .compactMap { $0 }
            return ([reading.label + " " + used] + detail).joined(separator: ", ")
        }
        let banked = BubblePanel.groups(meters.readings).compactMap { group -> String? in
            guard let resets = group.lead?.availableResets(at: now), !resets.isEmpty else { return nil }
            let count = resets.count
            let noun = count == 1 ? "reset" : "resets"
            let dates = resets.map(\.expiryDateText).formatted(.list(type: .and))
            return "\(group.name): \(count) banked \(noun), expiring \(dates)"
        }
        let spark = meters.spark.map {
            SparkDrawing.accessibilityText($0, lanes: meters.sparkLanes, averageSpeed: meters.sparkAverage,
                                           averageAt: meters.sparkAverageAt,
                                           historyMinutes: meters.sparkMinutes, at: now)
        }
        setAccessibilityValue((usage + banked + [spark].compactMap { $0 }).joined(separator: ". "))
        meters.needsDisplay = true
    }

    func setStage(_ stage: DockStage) {
        meters.stage = stage
        meters.needsDisplay = true
    }

    func setSparkMinutes(_ minutes: Int) {
        meters.sparkMinutes = minutes
    }

    func setSparkLanes(_ lanes: Int) {
        meters.sparkLanes = lanes
        refreshUsageDisplay()
    }

    func setTheme(_ theme: DocksideTheme) {
        meters.theme = theme
        backdrop.setTheme(theme)
        meters.needsDisplay = true
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        meters.needsDisplay = true
    }
}

@MainActor
final class UsageMetersView: NSView {
    var readings: [UsageReading] = []
    var spark: SparkStatus?
    /// Average over plotted decoding samples, used when an older Ladder or legacy health averages nothing.
    var sparkAverage: Double?
    var sparkAverageAt: Date?
    var sparkMinutes = DocksideSettings.sparkHistoryDefault
    /// The Spark Lanes setting: 0 follows the reported lanes, 1...16 shows that many.
    var sparkLanes = 0
    var theme: DocksideTheme = .material
    var stage: DockStage = .normal
    /// Fixed clock for the countdown text; nil reads the current time at each draw.
    var now: Date?
    override var isFlipped: Bool { false }

    private var groups: [BubblePanel.UsageGroup] { BubblePanel.groups(readings.filter { !$0.hoverOnly }) }

    override func draw(_ dirtyRect: NSRect) {
        switch stage {
        case .normal: drawNormalMeters()
        case .compact: drawCompactMeters()
        case .pinchedPlus, .pinched, .micro: drawPinchedMeters()
        case .hidden, .pinchedStatsOnly: break
        }
    }

    // MARK: Normal usage columns

    private func drawNormalMeters() {
        let height = bounds.height
        let groups = self.groups
        let count = groups.count + (spark == nil ? 0 : 1)
        guard count > 0 else { return }
        let now = self.now ?? Date()
        let layout = BubblePanel.normalLayout(height: height, count: count)
        guard bounds.width >= layout.width - 0.5 else { return }
        let s = BubblePanel.normalScale(height)
        let palette = docksidePalette
        for (index, group) in groups.enumerated() {
            let x = layout.inset + CGFloat(index) * (layout.columnWidth + layout.gap)
            if index > 0 {
                CockpitDraw.divider(at: x - layout.gap / 2, height: height, scale: s, color: palette.border)
            }
            guard let lead = group.lead else { continue }
            drawNormalCell(group, lead: lead, in: NSRect(x: x, y: 0, width: layout.columnWidth, height: height),
                           at: now, scale: s, palette: palette)
        }
        if let spark {
            let x = layout.inset + CGFloat(groups.count) * (layout.columnWidth + layout.gap)
            if !groups.isEmpty {
                CockpitDraw.divider(at: x - layout.gap / 2, height: height, scale: s, color: palette.border)
            }
            SparkDrawing.normal(spark, lanes: sparkLanes, averageSpeed: sparkAverage, averageAt: sparkAverageAt,
                                in: NSRect(x: x, y: 0, width: layout.columnWidth, height: height),
                                scale: s, theme: theme, palette: palette,
                                icon: BubblePanel.AccountIcon.images[.spark], at: now)
        }
    }

    /// One account cell at the approved geometry, in points at a 50-point Dock: icon and banked count top left,
    /// the weekly percent top right, the weekly bar with its pace needle at 23, and under it the thinner
    /// five-hour bar when the account has both windows.
    private func drawNormalCell(_ group: BubblePanel.UsageGroup, lead: UsageReading, in cell: NSRect, at now: Date,
                                scale s: CGFloat, palette: DocksidePalette) {
        let top = cell.maxY
        let weekly = group.displayedWeekly(at: now)
        let shown = weekly ?? group.fiveHour ?? lead
        let share = shown.share(at: now)
        let digits = share == nil ? "--" : String(format: "%.0f", locale: .current, shown.used ?? 0)
        let percentLeft = drawRightNumber(digits, unit: share == nil ? nil : "%", right: cell.maxX,
                                          top: top - 4 * s, width: cell.width - 17 * s, scale: s,
                                          color: share == nil ? palette.secondary : palette.primary,
                                          unitColor: palette.secondary, digitSize: 14.5, unitSize: 9.5)
        let labelRight = percentLeft - 4 * s
        let labelFont = NSFont.systemFont(ofSize: 9.5 * s, weight: .semibold)
        let badgeGap = 2.5 * s
        var badges: [(text: String, font: NSFont, color: NSColor)] = []
        if weekly == nil {
            badges.append(("5h", labelFont, palette.legible(palette.fiveHour(group.barProvider))))
        }
        let banked = lead.availableResets(at: now).count
        if banked > 0 {
            let font = NSFont.systemFont(ofSize: 9.5 * s, weight: .medium)
            badges.append(("↻\(banked)", font, palette.resetText))
        }
        let widths = badges.map { ceil(textSize($0.text, font: $0.font).width) + s }
        let nameWidth = max(0, labelRight - cell.minX - widths.reduce(0, +) - badgeGap * CGFloat(badges.count))
        func labelRect(x: CGFloat, width: CGFloat) -> NSRect {
            NSRect(x: x, y: top - 18.5 * s, width: width, height: 14 * s)
        }
        var left = cell.minX
        if group.icon != nil, nameWidth > 0 {
            let iconBox = NSRect(x: left, y: top - 18 * s, width: min(30 * s, nameWidth), height: 13 * s)
            left += min(nameWidth, BubblePanel.drawGroupIcon(group, in: iconBox, palette: palette, centered: false))
        } else {
            let width = min(nameWidth, ceil(textSize(group.name, font: labelFont).width) + s)
            var name = group.name
            // Keep an identifying letter when AppKit's ellipsis would take the entire label.
            if let initial = name.first, textSize("\(initial)…", font: labelFont).width > width {
                name = String(initial)
            }
            drawText(name, in: labelRect(x: left, width: width), font: labelFont, color: palette.primary)
            left += width
        }
        for (badge, width) in zip(badges, widths) {
            if left > cell.minX { left += badgeGap }
            let fit = min(width, labelRight - left)
            guard fit > 0 else { break }
            drawText(badge.text, in: labelRect(x: left, width: fit), font: badge.font, color: badge.color)
            left += fit
        }
        drawUsageRow(shown, in: NSRect(x: cell.minX, y: top - 31 * s, width: cell.width, height: 8 * s), at: now,
                     palette: palette, scale: s, needleHeight: 13 * s, needleWidth: 2 * s, needleAlpha: 1)
        if weekly != nil, let fiveHour = group.fiveHour, fiveHour.share(at: now) != nil {
            drawUsageRow(fiveHour, in: NSRect(x: cell.minX, y: top - 41 * s, width: cell.width, height: 4 * s), at: now,
                         palette: palette, scale: s, needleHeight: 7 * s, needleWidth: 1.3 * s, needleAlpha: 0.85)
        }
    }

    private func drawUsageRow(_ reading: UsageReading, in bar: NSRect, at now: Date, palette: DocksidePalette,
                              scale s: CGFloat, needleHeight: CGFloat, needleWidth: CGFloat, needleAlpha: CGFloat) {
        let color = meterFillColor(for: reading, palette: palette)
        let pace = reading.pace(at: now)
        let path = CockpitDraw.themedBarPath(bar, theme: theme, scale: s)
        CockpitDraw.fillUsageBar(bar, clip: path, share: reading.share(at: now) ?? 0, pace: pace, lit: color,
                                 ghost: palette.ghost(color))
        guard let pace else { return }
        CockpitDraw.paceNeedle(x: bar.minX + min(bar.width - 1, max(1, bar.width * pace)), centerY: bar.midY,
                               height: needleHeight, width: needleWidth, palette: palette, alpha: needleAlpha)
    }

    @discardableResult
    private func drawAccountLabel(_ group: BubblePanel.UsageGroup, in rect: NSRect, font: NSFont,
                                  color: NSColor, iconBottom: CGFloat, centered: Bool = false) -> CGFloat {
        if let icon = group.icon, let image = BubblePanel.AccountIcon.images[icon] {
            let scale = BubblePanel.scale(bounds.height)
            let fitHeight = rect.width * image.size.height / image.size.width
            let targetHeight = min(BubblePanel.AccountIcon.height * scale, fitHeight, rect.height)
            let top = min(rect.midY + targetHeight / 2, bounds.maxY - BubblePanel.AccountIcon.topInset * scale)
            let iconHeight = min(targetHeight, top - iconBottom)
            let iconWidth = iconHeight * image.size.width / image.size.height
            if iconHeight > 0, iconWidth <= rect.width {
                let x = centered ? rect.midX - iconWidth / 2 : rect.minX
                let iconRect = NSRect(x: x, y: top - iconHeight, width: iconWidth, height: iconHeight)
                if let tint = group.iconTint(docksidePalette) {
                    SparkDrawing.drawTinted(image, in: iconRect, color: tint)
                } else {
                    image.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1,
                               respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                }
                return ceil(iconWidth)
            }
        }
        drawText(group.name, in: rect, font: font, color: color, alignment: centered ? .center : .left)
        return min(rect.width, ceil(textSize(group.name, font: font).width))
    }

    // MARK: Compact: one cell per account, twin vertical bars

    private func drawCompactMeters() {
        let now = self.now ?? Date()
        let groups = self.groups
        let count = groups.count
        let height = bounds.height
        let scale = BubblePanel.scale(height)
        let palette = docksidePalette
        if let spark {
            let width = BubblePanel.compactCellWidth
            let center = count == 0 ? bounds.midX : bounds.maxX - 8 - width / 2
            let cell = NSRect(x: center - width / 2, y: 0, width: width, height: height)
            SparkDrawing.compact(spark, lanes: sparkLanes, averageSpeed: sparkAverage, averageAt: sparkAverageAt,
                                 in: cell, scale: scale,
                                 palette: palette, icon: BubblePanel.AccountIcon.images[.spark], at: now)
        }
        let accountWidth = bounds.width - (spark == nil ? 0 : BubblePanel.compactSparkWidth)
        guard let layout = BubblePanel.compactMeterLayout(available: accountWidth, count: count) else { return }
        let verticalInset = min(4, height * 0.07)
        let nameFont = NSFont.systemFont(ofSize: min(11, max(7.5, layout.meterWidth * 0.22)), weight: .medium)
        let percentFont = NSFont.monospacedDigitSystemFont(
            ofSize: min(12, max(8, layout.meterWidth * 0.22)), weight: .semibold)
        let nameHeight = max(fontHeight(nameFont), BubblePanel.AccountIcon.height * scale)
        let percentHeight = fontHeight(percentFont)
        let labelGap = max(1, height * 0.018)
        let nameY = height - BubblePanel.AccountIcon.topInset * scale - nameHeight
        let percentY = nameY - labelGap - percentHeight
        let meterGap = max(1, height * 0.02)
        let barHeight = max(0, percentY - meterGap - verticalInset)
        guard barHeight > 0 else { return }
        let stack = BubblePanel.compactStackLayout(meterWidth: layout.meterWidth)
        let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
        let barY = (verticalInset / pixel).rounded() * pixel
        let barTop = ((verticalInset + barHeight) / pixel).rounded() * pixel

        for index in 0..<(spark == nil ? count - 1 : count) {
            let gap = index == count - 1 ? BubblePanel.compactSparkGap : layout.gap
            let x = layout.inset + CGFloat(index + 1) * layout.meterWidth + CGFloat(index) * layout.gap + gap / 2
            let separator = NSBezierPath()
            separator.lineWidth = theme == .material ? 0.5 : 0.75
            separator.move(to: NSPoint(x: x, y: verticalInset))
            separator.line(to: NSPoint(x: x, y: height - verticalInset))
            palette.border.setStroke()
            separator.stroke()
        }

        for (index, group) in groups.enumerated() {
            let cellX = layout.inset + CGFloat(index) * (layout.meterWidth + layout.gap)
            let cell = NSRect(x: cellX, y: 0, width: layout.meterWidth, height: height)
            drawAccountLabel(group, in: NSRect(x: cell.minX, y: nameY, width: cell.width, height: nameHeight),
                             font: nameFont, color: palette.primary, iconBottom: nameY, centered: true)

            // "64 72": five-hour in its tint, weekly beside it; a single window is one number.
            let tint = palette.fiveHour(group.barProvider)
            let rich = palette.provider(group.barProvider)
            let displayedWeekly = group.displayedWeekly(at: now)
            var pieces: [(String, NSColor)] = []
            if let fiveHour = group.fiveHour, displayedWeekly != nil {
                pieces.append((Self.bare(fiveHour.percentageText(at: now)), palette.usageText(group.barProvider, fiveHour: true)))
            }
            if let lead = displayedWeekly ?? group.fiveHour {
                let single = group.fiveHour == nil || displayedWeekly == nil
                let color = single && theme != .material
                    ? palette.usageText(group.barProvider, fiveHour: lead.isFiveHour) : palette.primary
                pieces.append((single ? lead.percentageText(at: now) : Self.bare(lead.percentageText(at: now)),
                               color))
            }
            let space: CGFloat = 4
            let widths = pieces.map { ceil(textSize($0.0, font: percentFont).width) }
            var cursor = cell.midX - (widths.reduce(0, +) + space * CGFloat(max(0, pieces.count - 1))) / 2
            for (piece, width) in zip(pieces, widths) {
                drawText(piece.0, in: NSRect(x: cursor, y: percentY, width: width + 1, height: percentHeight),
                         font: percentFont, color: piece.1)
                cursor += width + space
            }

            // Every cell's stacks share one footprint on whole pixels: a pair splits it, a single fills it.
            var bars: [(UsageReading, CGFloat, NSColor)] = []
            if let fiveHour = group.fiveHour {
                bars.append((fiveHour, displayedWeekly == nil ? stack.span : stack.fiveHour, tint))
            }
            if let weekly = displayedWeekly {
                bars.append((weekly, group.fiveHour == nil ? stack.span : stack.weekly, rich))
            }
            var barX = ((cell.midX - stack.span / 2) / pixel).rounded() * pixel
            for (reading, width, color) in bars {
                let track = NSRect(x: barX, y: barY, width: width, height: barTop - barY)
                drawCompactBar(reading, color: color, in: track, pixel: pixel, now: now, palette: palette)
                barX += width + stack.gap
            }
        }
    }

    private static func bare(_ percent: String) -> String {
        percent.hasSuffix("%") ? String(percent.dropLast()) : percent
    }

    private func drawCompactBar(_ reading: UsageReading, color: NSColor, in track: NSRect,
                                pixel: CGFloat, now: Date, palette: DocksidePalette) {
        let share = reading.share(at: now) ?? 0
        let radius = min(track.width / 2, reading.isFiveHour ? 2.5 : 3)
        CockpitDraw.clipping(to: track, radius: radius) {
            palette.ghost(color).setFill()
            track.fill()
            guard share > 0 else { return }
            let fill = NSRect(x: track.minX, y: track.minY, width: track.width, height: track.height * share)
            color.setFill()
            fill.fill()
            let capHeight = min(1.5, fill.height)
            DocksidePalette.mix(color, .white, 0.45).setFill()
            NSRect(x: fill.minX, y: fill.maxY - capHeight, width: fill.width, height: capHeight).fill()
        }
        if let pace = reading.pace(at: now) {
            let tickHeight = min(1.5, track.height)
            let desiredY = track.minY + track.height * pace - tickHeight / 2
            let tickY = min(track.maxY - tickHeight, max(track.minY, (desiredY / pixel).rounded() * pixel))
            palette.primary.setFill()
            NSRect(x: track.minX - 1, y: tickY, width: track.width + 2, height: tickHeight).fill()
        }
    }

    // MARK: Pinched and micro

    private func drawPinchedMeters() {
        let groups = self.groups
        let count = groups.count + (spark == nil ? 0 : 1)
        guard count > 0 else { return }
        let now = self.now ?? Date()
        let palette = docksidePalette
        if stage == .micro {
            let step = min(7, max(0, (bounds.height - 10) / CGFloat(count)))
            for (index, group) in groups.enumerated() {
                let center = bounds.midY + (CGFloat(count - 1) / 2 - CGFloat(index)) * step
                let rows: [(UsageReading?, NSRect)] = [
                    (group.fiveHour, NSRect(x: bounds.midX - 6, y: center + 0.25, width: 12, height: min(1.5, step / 2))),
                    (group.weekly, NSRect(x: bounds.midX - 6, y: center - 1.75, width: 12, height: min(2, step / 2)))
                ]
                for case (let reading?, let rect) in rows {
                    palette.track.setFill()
                    NSRect(x: rect.minX, y: rect.midY - 0.375, width: rect.width, height: 0.75).fill()
                    meterFillColor(for: reading, palette: palette).setFill()
                    NSRect(x: rect.minX, y: rect.minY,
                           width: rect.width * (reading.share(at: now) ?? 0), height: rect.height).fill()
                    if let pace = reading.pace(at: now) {
                        palette.primary.setFill()
                        NSRect(x: rect.minX + rect.width * pace - 0.25, y: rect.minY - 0.5,
                               width: 0.5, height: rect.height + 1).fill()
                    }
                }
            }
            if let spark {
                let center = bounds.midY - CGFloat(count - 1) / 2 * step
                SparkDrawing.micro(spark, lanes: sparkLanes, center: NSPoint(x: bounds.midX, y: center), palette: palette,
                                   at: now)
            }
            return
        }

        var start: CGFloat = 5
        let available = readings.lazy.filter { !$0.hoverOnly }
        if stage == .pinchedPlus, let hero = available.max(by: { ($0.share(at: now) ?? -1) < ($1.share(at: now) ?? -1) }) {
            let cell = NSRect(x: 5, y: bounds.midY, width: 38, height: 17)
            let heroColor = palette.usageText(hero.barProvider, fiveHour: hero.isFiveHour)
            drawText(hero.percentageText(at: now), in: cell,
                     font: fittedMeterFont("100%", width: cell.width, size: 14, weight: .bold),
                     color: heroColor, alignment: .center)
            drawText(heroTag(hero), in: NSRect(x: 5, y: bounds.midY - 12, width: 38, height: 11),
                     font: .systemFont(ofSize: 8, weight: .medium), color: palette.secondary, alignment: .center)
            palette.border.setFill()
            NSRect(x: 45, y: 10, width: 0.5, height: max(0, bounds.height - 20)).fill()
            start = 48
        }
        let accountWidth = bounds.width - (spark == nil ? 0 : BubblePanel.pinchedSparkWidth)
        if let spark {
            let center = groups.isEmpty ? bounds.midX : accountWidth + BubblePanel.pinchedSparkWidth / 2 - 1
            SparkDrawing.pinched(spark, lanes: sparkLanes, center: NSPoint(x: center, y: bounds.midY),
                                 height: max(0, bounds.height - 18), palette: palette, at: now)
        }
        guard !groups.isEmpty else { return }
        let step = max(0, (accountWidth - start - 5) / CGFloat(groups.count))
        let pair = min(7, max(0, step - 1.5))
        let fiveWidth = pair * 2 / 7, gap = pair / 7, weekWidth = pair * 4 / 7
        for (index, group) in groups.enumerated() {
            let left = start + CGFloat(index) * step + (step - pair) / 2
            if let fiveHour = group.fiveHour {
                drawVertical(fiveHour, color: palette.fiveHour(group.barProvider), x: left + fiveWidth / 2, y: 9,
                             height: max(0, bounds.height - 18), width: fiveWidth, now: now,
                             overhang: fiveWidth + 1.5)
            }
            if let weekly = group.weekly {
                drawVertical(weekly, color: palette.provider(group.barProvider),
                             x: left + fiveWidth + gap + weekWidth / 2, y: 9,
                             height: max(0, bounds.height - 18), width: weekWidth, now: now,
                             overhang: weekWidth + 1.5)
            }
        }
    }

    private func drawVertical(_ reading: UsageReading, color: NSColor, x: CGFloat, y: CGFloat, height: CGFloat,
                              width: CGFloat, now: Date, overhang: CGFloat) {
        let palette = docksidePalette
        let share = reading.share(at: now) ?? 0
        palette.ghost(color).setFill()
        NSRect(x: x - width / 2, y: y, width: width, height: height).fill()
        color.setFill()
        NSRect(x: x - width / 2, y: y, width: width, height: height * share).fill()
        if share >= 0.9 {
            NSRect(x: x - width / 2, y: y + height + 2, width: width, height: 1).fill()
        }
        if let pace = reading.pace(at: now), overhang > 0 {
            palette.primary.setFill()
            NSRect(x: x - overhang / 2, y: y + height * pace - 0.5, width: overhang, height: 1).fill()
        }
    }

    private func heroTag(_ reading: UsageReading) -> String {
        let window = reading.isFiveHour ? "5H" : "WK"
        switch reading.provider {
        case .claude: return "CL " + window
        case .codex: return "CDX"
        case .gemini: return "GEM"
        case .grok: return "GRK"
        case .deepseek: return "DSK"
        case .openrouter: return "OR"
        case .feed:
            let name = BubblePanel.baseName(reading)
            let prefix = String(name.prefix(2)).uppercased()
            return reading.duration == nil ? prefix : prefix + " " + window
        }
    }
}

@MainActor
final class GlassBackdropView: NSView {
    private let content: NSView
    private var glassView: NSView?
    private let glassContent = NSView()
    private let legacyView = NSVisualEffectView(frame: .zero)
    private let opaqueView: OpaqueBackdropView
    private let cornerRadius: CGFloat
    private var theme = DocksideTheme.material
    private var glassSettings: (tinted: Bool, dark: Bool, reduced: Bool)?

    init(contentView: NSView, cornerRadius: CGFloat) {
        content = contentView
        self.cornerRadius = cornerRadius
        opaqueView = OpaqueBackdropView(cornerRadius: cornerRadius)
        super.init(frame: .zero)
        glassContent.wantsLayer = true
        glassContent.layer?.masksToBounds = true
        legacyView.material = .hudWindow
        legacyView.blendingMode = .behindWindow
        legacyView.state = .active
        legacyView.wantsLayer = true
        legacyView.layer?.masksToBounds = true
        addSubview(opaqueView)
        addSubview(content)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        glassView?.frame = bounds
        glassContent.frame = bounds
        legacyView.frame = bounds
        opaqueView.frame = bounds
        content.frame = bounds
        if theme.usesGlass {
            let radius = min(cornerRadius, max(8, (bounds.height * 0.26).rounded()))
            if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
                glass.cornerRadius = radius
            }
            glassContent.layer?.cornerRadius = radius
            legacyView.layer?.cornerRadius = radius
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
        opaqueView.needsDisplay = true
        content.needsDisplay = true
    }

    func setTheme(_ theme: DocksideTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        opaqueView.theme = theme
        opaqueView.needsDisplay = true
        glassSettings = nil
        if !theme.usesGlass {
            glassView?.removeFromSuperview()
            glassView = nil
            legacyView.removeFromSuperview()
            opaqueView.isHidden = false
        }
        refreshAppearance()
    }

    func refreshAppearance() {
        guard theme.usesGlass else { return }
        let tinted = UserDefaults.standard.bool(forKey: "NSGlassDiffusionSetting")
        let dark = docksidePalette.dark
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if let settings = glassSettings, settings.tinted == tinted, settings.dark == dark, settings.reduced == reduced {
            return
        }
        glassSettings = (tinted, dark, reduced)
        opaqueView.isHidden = !reduced
        if #available(macOS 26.0, *) {
            if glassView == nil, !reduced {
                let glass = NSGlassEffectView(frame: bounds)
                glass.contentView = glassContent
                glassView = glass
                addSubview(glass, positioned: .below, relativeTo: content)
            }
            if let glass = glassView as? NSGlassEffectView {
                glass.isHidden = reduced
                glass.style = tinted ? .regular : .clear
                glass.tintColor = tinted ? (dark ? NSColor.black : .white).withAlphaComponent(BubblePanel.tintAlpha) : nil
                glassContent.layer?.backgroundColor = !tinted || !dark ? nil
                    : NSColor.black.withAlphaComponent(BubblePanel.darkGlassVeilAlpha).cgColor
                glassContent.layer?.borderWidth = tinted ? 1 : 0
                glassContent.layer?.borderColor = NSColor.white.withAlphaComponent(BubblePanel.glassRimAlpha).cgColor
            }
        } else {
            if legacyView.superview == nil { addSubview(legacyView, positioned: .below, relativeTo: content) }
            legacyView.isHidden = reduced
        }
        needsLayout = true
    }
}

@MainActor
private final class OpaqueBackdropView: NSView {
    private let cornerRadius: CGFloat
    var theme = DocksideTheme.material

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let palette = docksidePalette
        guard theme == .material else {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return
        }
        let radius = DocksidePalette.cornerRadius(height: bounds.height)
        let plate = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
        palette.plate.setFill()
        plate.fill()
        palette.border.setStroke()
        plate.lineWidth = 0.5
        plate.stroke()
    }
}

private func meterFillColor(for reading: UsageReading, palette: DocksidePalette) -> NSColor {
    reading.isFiveHour ? palette.fiveHour(reading.barProvider) : palette.provider(reading.barProvider)
}
