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
            let date = now + 2 * 86400 + Double(index * 20)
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

    /// A week of saved points per weekly and Fable reading, so the trajectory charts draw real curves.
    private static func seedHistory(_ history: UsageHistory, _ readings: [UsageReading], at now: Date) {
        for reading in readings where reading.isCurrent(at: now) && !reading.isFiveHour {
            guard let used = reading.used, let reset = reading.resetsAt, let duration = reading.duration else { continue }
            let key = (reading.account ?? reading.label) + (reading.hoverOnly ? "#fable" : "")
            let start = reset.addingTimeInterval(-duration)
            let steps = 30
            for step in 0..<steps {
                let fraction = Double(step) / Double(steps)
                let wobble = 1 + 0.12 * sin(Double(step) * 1.7)
                let value = min(used, used * pow(fraction, 1.3) * wobble)
                let at = start.addingTimeInterval((now.timeIntervalSince(start) - 3600) * fraction)
                history.record(key: key, used: value, resetsAt: reset, duration: duration, at: at)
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
        precondition((478...540).contains(beside.width) && beside.height == dock.frame.height)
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
        let dirty = NSRect(x: 0, y: 0, width: card.bounds.width, height: 36)
        let statusBand = NSRect(x: 24, y: 190, width: 440, height: 18)
        let emptyBand = NSRect(x: 14, y: 44, width: 300, height: 18)
        let fullSpark = render(card, background: false)
        precondition(regionPixels(fullSpark, statusBand).contains { $0 != 0 }, "Spark card must paint on a full redraw")
        let partialSpark = render(card, background: false, draw: { card.draw(dirty) })
        precondition(regionPixels(partialSpark, statusBand).allSatisfy { $0 == 0 },
                     "A partial redraw outside the Spark card must leave the status band alone")
        panel.updateSpark(nil)
        card.frame.size = card.fit(maxWidth: 330)
        let empty = render(card, background: false, draw: { card.draw(NSRect(x: 0, y: 0, width: card.bounds.width, height: 36)) })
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
            let y = Int(42.25 * CGFloat(scale))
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
            let corner = image.colorAt(x: Int(13.6 * CGFloat(scale)), y: Int(40.6 * CGFloat(scale)))
            precondition((theme == .ticks) == (corner.map { matches(color, $0, tolerance: 0.12) } ?? false)
                         || theme == .pixel, "Rounded ticks must be soft rectangles, never round bubbles")
        }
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

    /// Pixel values in a crop measured from the top left in points.
    private static func regionPixels(_ image: NSBitmapImageRep, _ region: NSRect) -> [UInt32] {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let x = Int((region.minX * scale).rounded())..<Int((region.maxX * scale).rounded())
        let y = Int((region.minY * scale).rounded())..<Int((region.maxY * scale).rounded())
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
        return hue > -0.06 && hue < 0.045
    }

    private static func firstRedPixel(_ image: NSBitmapImageRep) -> (x: Int, y: Int, rgba: [Int])? {
        var rgba = [Int](repeating: 0, count: 4)
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                image.getPixel(&rgba, atX: x, y: y)
                if rgba[3] > 204, isRed(CGFloat(rgba[0]), CGFloat(rgba[1]), CGFloat(rgba[2])) { return (x, y, rgba) }
            }
        }
        return nil
    }

    private static func hasColor(_ color: NSColor, in image: NSBitmapImageRep, tolerance: CGFloat = 0.04) -> Bool {
        guard let expected = color.usingColorSpace(.sRGB) else { return false }
        var rgba = [Int](repeating: 0, count: 4)
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                image.getPixel(&rgba, atX: x, y: y)
                if rgba[3] > 204, abs(CGFloat(rgba[0]) / 255 - expected.redComponent) < tolerance,
                   abs(CGFloat(rgba[1]) / 255 - expected.greenComponent) < tolerance,
                   abs(CGFloat(rgba[2]) / 255 - expected.blueComponent) < tolerance { return true }
            }
        }
        return false
    }

}
