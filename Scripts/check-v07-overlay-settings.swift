import AppKit

extension BubblePanel {
    fileprivate var usageOverlay: HoverCardPanel { hoverCard }
}

extension SystemStatsView {
    fileprivate var statsOverlay: StatsHoverPanel { hoverPanel }
    fileprivate var historySampleCount: Int { history.samples(at: reading?.sampledAt ?? Date()).count }
}

@main
@MainActor
private enum OverlaySettingsCheck {
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        try verifyUsage()
        try await verifySettings()
        print("PASS Dockside v0.7 production overlays, settings actions, persisted defaults and Halfwin host layout")
    }

    private static var dock: DockLocation {
        DockLocation(frame: NSRect(x: 760, y: 5, width: 480, height: 50), orientation: .bottom,
                     screenFrame: NSRect(x: 0, y: 0, width: 1920, height: 1080), backingScale: 2)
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

    private static func verifyUsage() throws {
        let now = Date()
        let readings = usage(at: now)
        let panel = BubblePanel()
        defer { panel.stop() }
        panel.update(readings)
        for (index, offset) in [-45.0, -30, -15, -1].enumerated() {
            let time = UsageDate.format(now + offset)
            let json = """
            {"reachable":true,"models":["Sample Model"],"tps":\(12 + index * 2),
             "tps_at":"\(time)","checked_at":"\(time)","running":2,"waiting":1,"lanes_total":6,"lanes_ours":3}
            """
            panel.updateSpark(try JSONDecoder().decode(SparkStatus.self, from: Data(json.utf8)))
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
        precondition(words.components(separatedBy: "Fable 18%").count == 4)
        precondition(words.contains("Full reset · expires") && words.contains("Sample Model") && words.contains("Resets "))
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
                if theme == .material {
                    let mode = appearance == .aqua ? "light" : "dark"
                    try save(bubbleImage, name: "bubble-" + mode)
                    try save(aiImage, name: "ai-overlay-" + mode)
                }
                let palette = DocksidePalette(dark: appearance == .darkAqua)
                precondition(hasColor(palette.provider(.claude), in: bubbleImage), "Claude weekly bar, \(theme)")
                precondition(hasColor(.white, in: bubbleImage, tolerance: 0.015), "White pace tick, \(theme)")
                precondition(hasColor(palette.fable, in: aiImage), "Dedicated Fable bar, \(theme)")
                precondition(hasColor(palette.spark, in: aiImage), "Spark lane or chart, \(theme)")
                precondition(hasColor(palette.provider(.codex), in: aiImage), "Codex projection, \(theme)")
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
        let stats = SystemStatsView(frame: NSRect(x: 0, y: 0, width: 372, height: 50))
        let surface = NSPanel(contentRect: NSRect(x: 120, y: 8, width: 372, height: 50),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        surface.contentView = stats
        surface.orderFrontRegardless()
        defer { stats.dismissHover(); surface.orderOut(nil); strip.orderOut(nil) }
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
        let align = descendants(content).compactMap { $0 as? NSPopUpButton }.first!
        align.selectItem(withTitle: "Centered")
        precondition(align.sendAction(align.action, to: align.target) && settings.alignment == .centered)

        buttonNamed("Accounts & Feed").performClick(nil)
        let url = descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Usage Feed URL" }!
        precondition(window.makeFirstResponder(url) && url.currentEditor() != nil)
        url.currentEditor()?.string = "http://localhost:1/updated"
        window.makeFirstResponder(nil)
        buttonNamed("Apply").performClick(nil)
        precondition(UsageClient.feedURL(in: defaults)?.path == "/updated")
        precondition(settings.accounts().first?.name == "Codex")
        let reorder = descendants(content).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Move Studio up" }!
        reorder.performClick(nil)
        precondition(settings.accounts().map(\.name) == ["Codex", "Studio", "Claude", "Gemini"])
        buttonNamed("Studio").performClick(nil)
        precondition(!settings.accountEnabled("studio"))
        precondition(!settings.displayedReadings(usage(at: Date())).contains { $0.account == "Studio" })
        let organization = descendants(content).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel() == "Claude Organization ID" }!
        precondition(window.makeFirstResponder(organization))
        organization.currentEditor()?.string = "example-organization"
        window.makeFirstResponder(nil)
        precondition(defaults.string(forKey: "ClaudeOrganizationID") == "example-organization")
        buttonNamed("Clear").performClick(nil)
        precondition(UsageClient.feedURL(in: defaults) == nil)
        precondition(defaults.string(forKey: "UsageFeedAccounts") == "Codex,Claude,Studio,Gemini")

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
        let filtered = overlay.card.accessibilityValue() as? String ?? ""
        precondition(filtered.components(separatedBy: "60-second peak").count == 4 && !filtered.contains("GPU"), filtered)
    }

    private static func pump(until condition: () -> Bool) async {
        let end = Date() + 5
        while !condition(), Date() < end {
            pumpAppKit()
            await Task.yield()
        }
        precondition(condition(), "Timed out waiting for the production hover panel")
    }

    private static func pumpAppKit() {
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

    private static func render(_ view: NSView) -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let width = Int(view.bounds.width.rounded(.up))
        let height = Int(view.bounds.height.rounded(.up))
        let context = CGContext(data: nil, width: width * 2, height: height * 2,
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: 2, y: 2)
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        let appearance = view.appearance ?? view.effectiveAppearance
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        appearance.performAsCurrentDrawingAppearance {
            DocksidePalette(appearance).plate.setFill()
            view.bounds.fill()
            view.displayIgnoringOpacity(view.bounds, in: graphics)
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSBitmapImageRep(cgImage: context.makeImage()!)
        image.size = NSSize(width: width, height: height)
        return image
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
