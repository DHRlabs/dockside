import AppKit

enum DockAlignment: String, CaseIterable {
    case beside, centered

    var title: String { self == .beside ? "Beside Dock" : "Centered" }
}

/// A place Dockside can read one account's usage from. Every source is local to this Mac or the configured feed.
enum UsageSource: String, CaseIterable, Hashable {
    case feed
    case claudeDesktopCache
    case localT3Logs
    case localCodexCLI
    case localAntigravityCLI

    var title: String {
        switch self {
        case .feed: "Usage Feed"
        case .claudeDesktopCache: "Claude Desktop Cache"
        case .localT3Logs: "Local T3 Logs"
        case .localCodexCLI: "Local Codex CLI"
        case .localAntigravityCLI: "Local agy CLI"
        }
    }

    /// The short name shown on an account row's active-source pill.
    var pillTitle: String {
        switch self {
        case .feed: "Feed"
        case .claudeDesktopCache: "Cache"
        case .localT3Logs: "T3 Logs"
        case .localCodexCLI: "Codex CLI"
        case .localAntigravityCLI: "agy CLI"
        }
    }
}

/// How often the local sources are read. The first interval serves the feed, the Claude cache and T3 logs;
/// the second serves the Codex and agy command-line tools.
enum PollingCadence: String, CaseIterable {
    case fast, balanced, calm

    static let preferenceKey = "DocksidePollingCadence"

    var title: String {
        switch self {
        case .fast: "Fast (15s / 60s)"
        case .balanced: "Balanced (30s / 60s)"
        case .calm: "Calm (60s / 180s)"
        }
    }

    var localFeedInterval: TimeInterval {
        switch self {
        case .fast: 15
        case .balanced: 30
        case .calm: 60
        }
    }

    var cliInterval: TimeInterval { self == .calm ? 180 : 60 }
}

struct DocksideSettings {
    enum Toggle: String, CaseIterable {
        case aiUsage = "DocksideShowAIUsage"
        case systemStats = "DocksideShowSystemStats"
        case spark = "DocksideShowSpark"
        case cpu = "DocksideShowCPU"
        case gpu = "DocksideShowGPU"
        case ram = "DocksideShowRAM"
        case temperature = "DocksideShowTemperature"
        case comet = "DocksideOverloadComet"
        case peak = "DocksidePeakHold"

        var title: String {
            switch self {
            case .aiUsage: "Show AI Usage"
            case .systemStats: "Show System Stats"
            case .spark: "Show Spark"
            case .cpu: "CPU"
            case .gpu: "GPU"
            case .ram: "RAM & Swap"
            case .temperature: "Temperature"
            case .comet: "Overload Comet"
            case .peak: "Peak-Hold Markers"
            }
        }
    }

    struct Account {
        let key: String
        let name: String
    }

    static let themeKey = "DocksideTheme"
    static let alignmentKey = "DocksideAlignment"
    /// 0 follows the lanes the Spark reports (Auto); 1...12 shows that many.
    static let sparkLanesKey = "DocksideSparkLanes"
    static let sparkHistoryKey = "DocksideSparkHistoryMinutes"
    static let sparkLaneRange = 1...12
    static let sparkHistoryRange = 15...120
    static let sparkHistoryStep = 15
    static let sparkHistoryDefault = 15
    private static let orderKey = "DocksideAccountOrder"
    private static let disabledKey = "DocksideDisabledAccounts"
    static let accountSourcesKey = "DocksideAccountSources"
    static let feedAccountsKey = "UsageFeedAccounts"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var theme: DocksideTheme { DocksideTheme(rawValue: defaults.string(forKey: Self.themeKey) ?? "") ?? .material }
    var unit: TemperatureUnit {
        TemperatureUnit(rawValue: defaults.string(forKey: TemperatureUnit.preferenceKey) ?? "") ?? .system
    }
    var alignment: DockAlignment {
        DockAlignment(rawValue: defaults.string(forKey: Self.alignmentKey) ?? "") ?? .beside
    }

    var sparkLanes: Int {
        let value = defaults.integer(forKey: Self.sparkLanesKey)
        return value <= 0 ? 0 : min(Self.sparkLaneRange.upperBound, value)
    }

    func setSparkLanes(_ lanes: Int) {
        defaults.set(lanes <= 0 ? 0 : min(Self.sparkLaneRange.upperBound, lanes), forKey: Self.sparkLanesKey)
    }

    var sparkHistoryMinutes: Int {
        guard defaults.object(forKey: Self.sparkHistoryKey) != nil else { return Self.sparkHistoryDefault }
        return Self.snapHistory(defaults.integer(forKey: Self.sparkHistoryKey))
    }

    func setSparkHistoryMinutes(_ minutes: Int) {
        defaults.set(Self.snapHistory(minutes), forKey: Self.sparkHistoryKey)
    }

    /// The nearest 15-minute step inside 15...120.
    static func snapHistory(_ minutes: Int) -> Int {
        let step = sparkHistoryStep
        let snapped = Int((Double(minutes) / Double(step)).rounded()) * step
        return min(sparkHistoryRange.upperBound, max(sparkHistoryRange.lowerBound, snapped))
    }

    /// "15 min", "1 hr", "1h 15m", "2 hr".
    static func historyShort(_ minutes: Int) -> String { minutesShort(snapHistory(minutes)) }

    /// Any minute count as "20 min", "1 hr", "1h 20m", without snapping to the history steps (chart ticks).
    static func minutesShort(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) hr" : "\(minutes / 60)h \(minutes % 60)m"
    }

    /// "30 minutes", "1 hour", "1 hour 15 minutes", "2 hours".
    static func historySpoken(_ minutes: Int) -> String {
        let minutes = snapHistory(minutes)
        let hours = minutes / 60, rest = minutes % 60
        let hourText = hours == 0 ? "" : hours == 1 ? "1 hour" : "\(hours) hours"
        let minuteText = rest == 0 ? "" : "\(rest) minutes"
        return [hourText, minuteText].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func enabled(_ toggle: Toggle) -> Bool {
        defaults.object(forKey: toggle.rawValue) == nil || defaults.bool(forKey: toggle.rawValue)
    }

    func set(_ toggle: Toggle, enabled: Bool) { defaults.set(enabled, forKey: toggle.rawValue) }

    private var order: [String] { defaults.stringArray(forKey: Self.orderKey) ?? [] }
    private var disabled: Set<String> { Set(defaults.stringArray(forKey: Self.disabledKey) ?? []) }

    static func accountKey(_ name: String) -> String {
        let key = name.lowercased()
        let account = key.hasPrefix("feed:") ? String(key.dropFirst(5)) : key
        return account == "antigravity" ? "gemini" : account
    }

    func accountEnabled(_ key: String) -> Bool { !disabled.contains(key) }

    var pollingCadence: PollingCadence {
        PollingCadence(rawValue: defaults.string(forKey: PollingCadence.preferenceKey) ?? "") ?? .fast
    }

    func setPollingCadence(_ cadence: PollingCadence) {
        defaults.set(cadence.rawValue, forKey: PollingCadence.preferenceKey)
    }

    /// Every source an account can ever use, whether or not the feed is configured.
    static func candidateSources(for accountKey: String) -> [UsageSource] {
        switch accountKey {
        case "claude": [.feed, .claudeDesktopCache, .localT3Logs]
        case "codex": [.feed, .localCodexCLI]
        case "gemini": [.feed, .localAntigravityCLI]
        default: [.feed]
        }
    }

    /// The sources that exist right now: the feed counts only when it is configured and lists the account.
    func availableSources(for accountKey: String, feedConfigured: Bool, feedAccountKeys: Set<String>) -> [UsageSource] {
        let feedAvailable = feedConfigured && feedAccountKeys.contains(accountKey)
        return Self.candidateSources(for: accountKey).filter { $0 != .feed || feedAvailable }
    }

    /// Available sources for this account under the saved feed settings.
    func availableSources(for accountKey: String) -> [UsageSource] {
        availableSources(for: accountKey, feedConfigured: UsageClient.feedURL(in: defaults) != nil,
                         feedAccountKeys: Set(UsageClient.feedAccountNames(in: defaults).map(Self.accountKey)))
    }

    private var savedSources: [String: [String]] {
        defaults.dictionary(forKey: Self.accountSourcesKey) as? [String: [String]] ?? [:]
    }

    /// True once the user has checked or unchecked a source for this account.
    func hasSourceOverride(for accountKey: String) -> Bool { savedSources[accountKey] != nil }

    /// The user's chosen sources, which may be empty. With no saved choice every source the account can use is on,
    /// so a feed and the local sources run together and the freshest reading wins.
    func enabledSources(for accountKey: String) -> Set<UsageSource> {
        guard let saved = savedSources[accountKey] else { return Set(Self.candidateSources(for: accountKey)) }
        return Set(saved.compactMap(UsageSource.init(rawValue:)))
            .intersection(Self.candidateSources(for: accountKey))
    }

    /// The sources that can run now: chosen and available.
    func activeSources(for accountKey: String) -> Set<UsageSource> {
        enabledSources(for: accountKey).intersection(availableSources(for: accountKey))
    }

    func setSource(_ source: UsageSource, enabled: Bool, for accountKey: String) {
        guard Self.candidateSources(for: accountKey).contains(source) else { return }
        var chosen = enabledSources(for: accountKey)
        if enabled { chosen.insert(source) } else { chosen.remove(source) }
        var saved = savedSources
        saved[accountKey] = UsageSource.allCases.filter(chosen.contains).map(\.rawValue)
        defaults.set(saved, forKey: Self.accountSourcesKey)
    }

    /// Saves the feed account list: trimmed, de-duplicated without regard to case, and cleared when empty.
    func setFeedAccountNames(_ names: [String]) {
        var cleaned: [String] = []
        for name in names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !cleaned.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                cleaned.append(trimmed)
            }
        }
        if cleaned.isEmpty { defaults.removeObject(forKey: Self.feedAccountsKey) }
        else { defaults.set(cleaned.joined(separator: ","), forKey: Self.feedAccountsKey) }
    }

    func setAccount(_ key: String, enabled: Bool) {
        var keys = disabled
        if enabled { keys.remove(key) } else { keys.insert(key) }
        defaults.set(keys.sorted(), forKey: Self.disabledKey)
    }

    /// Keep legacy feed order and locally available accounts until the user reorders.
    func accounts() -> [Account] {
        let configured = UsageClient.feedURL(in: defaults) == nil ? [] : UsageClient.feedAccountNames(in: defaults)
        let keys = Set(configured.map(Self.accountKey))
        var names: [String] = []
        if !keys.contains("claude") {
            names.append("Claude")
            if !keys.contains("codex") { names.append("Codex") }
        }
        for name in configured {
            names.append(name)
            if Self.accountKey(name) == "claude", !keys.contains("codex") { names.append("Codex") }
        }
        if !keys.contains("gemini") { names.append("Gemini") }
        var seen: Set<String> = []
        let accounts = names.compactMap { name -> Account? in
            let key = Self.accountKey(name)
            guard seen.insert(key).inserted else { return nil }
            return Account(key: key, name: key == "gemini" ? "Gemini" : name)
        }
        return sorted(accounts, by: \.key)
    }

    func moveAccount(_ key: String, by offset: Int) {
        var active = accounts().map(\.key)
        guard let index = active.firstIndex(of: key), active.indices.contains(index + offset) else { return }
        active.swapAt(index, index + offset)
        let known = Set(active)
        defaults.set(active + order.filter { !known.contains($0) }, forKey: Self.orderKey)
    }

    func displayedReadings(_ readings: [UsageReading]) -> [UsageReading] {
        func key(_ reading: UsageReading) -> String {
            Self.accountKey(reading.account ?? reading.label)
        }
        let hidden = disabled
        return sorted(readings.filter { !hidden.contains(key($0)) }, by: key)
    }

    private func sorted<Element>(_ elements: [Element], by key: (Element) -> String) -> [Element] {
        let preferred = order
        let ranks = Dictionary(preferred.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return elements.enumerated().sorted { left, right in
            let a = ranks[key(left.element), default: Int.max]
            let b = ranks[key(right.element), default: Int.max]
            return a == b ? left.offset < right.offset : a < b
        }.map(\.element)
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate {
    enum Section: Int, CaseIterable {
        case general, accounts, appearance, resources

        var title: String {
            switch self {
            case .general: "General"
            case .accounts: "Accounts & Feed"
            case .appearance: "Appearance"
            case .resources: "Resources"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .accounts: "person.crop.circle"
            case .appearance: "circle.lefthalf.filled"
            case .resources: "gauge.with.dots.needle.50percent"
            }
        }
    }

    private let settings: DocksideSettings
    private let onChange: () -> Void
    private let loginEnabled: () -> Bool
    private let onLogin: (Bool) -> Bool
    private let reportedLanes: () -> Int?
    private let sidebar = NSStackView()
    private let sections = NSViewController()
    private let scroll = NSScrollView()
    private let page = NSStackView()
    private var currentSection = Section.general
    private var feedField: NSTextField?
    private var feedStatus: NSTextField?
    private var organizationField: NSTextField?
    private var sidebarButtons: [NSButton] = []
    private var accountRows: NSStackView?
    private var feedAccountsField: NSTextField?
    private var cadencePicker: NSPopUpButton?
    private var expandedAccounts: Set<String> = []
    private var liveViews: [String: AccountLiveViews] = [:]
    private nonisolated(unsafe) var liveTimer: Timer?
    private var feedValidationError: String?
    /// The window's occlusion state; replaced in checks that cannot cover or uncover a real window.
    var occlusionState: (NSWindow) -> NSWindow.OcclusionState = { $0.occlusionState }
    private let sourceStatus: () -> UsageSourceSnapshot?
    private var themePicker: NSPopUpButton?
    private var unitPicker: NSPopUpButton?
    private var loginSwitch: NSSwitch?
    private var loginStatus: NSTextField?
    private var sparkLanesPicker: NSPopUpButton?
    private var sparkLanesStepper: NSStepper?
    private var sparkLanesCaption: NSTextField?
    private var sparkHistorySlider: NSSlider?
    private var sparkHistoryLabel: NSTextField?
    private var sparkRows: [NSView] = []

    init(settings: DocksideSettings, onChange: @escaping () -> Void,
         loginEnabled: @escaping () -> Bool, onLogin: @escaping (Bool) -> Bool,
         reportedLanes: @escaping () -> Int? = { nil },
         sourceStatus: @escaping () -> UsageSourceSnapshot? = { nil }) {
        self.settings = settings
        self.onChange = onChange
        self.loginEnabled = loginEnabled
        self.onLogin = onLogin
        self.reportedLanes = reportedLanes
        self.sourceStatus = sourceStatus
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 665, height: 460),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Dockside Settings"
        window.minSize = NSSize(width: 590, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build(window)
        window.setContentSize(NSSize(width: 665, height: 460))
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    deinit { liveTimer?.invalidate() }

    func open(section: Section? = nil) {
        if let section { showSection(section) }
        else if window?.isVisible == false { showSection(currentSection) }
        else { syncMenuSelections() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        updateLiveTimer()
    }

    func syncMenuSelections() {
        themePicker?.selectItem(at: DocksideTheme.allCases.firstIndex(of: settings.theme) ?? 0)
        unitPicker?.selectItem(at: TemperatureUnit.allCases.firstIndex(of: settings.unit) ?? 0)
        loginSwitch?.state = loginEnabled() ? .on : .off
        cadencePicker?.selectItem(at: PollingCadence.allCases.firstIndex(of: settings.pollingCadence) ?? 0)
        syncSparkRows()
    }

    /// Spark Lanes and Spark History show the saved values; both dim while Show Spark is off.
    func syncSparkRows() {
        let reported = reportedLanes()
        let lanes = settings.sparkLanes
        if let picker = sparkLanesPicker {
            picker.removeAllItems()
            let auto = NSMenuItem(title: reported.map { "Auto (\($0))" } ?? "Auto", action: nil, keyEquivalent: "")
            auto.tag = 0
            picker.menu?.addItem(auto)
            picker.menu?.addItem(.separator())
            var counts = [2, 4, 6, 8]
            if lanes > 0, !counts.contains(lanes) { counts = (counts + [lanes]).sorted() }
            for count in counts {
                let item = NSMenuItem(title: count == 1 ? "1 lane" : "\(count) lanes", action: nil, keyEquivalent: "")
                item.tag = count
                picker.menu?.addItem(item)
            }
            picker.selectItem(withTag: lanes)
        }
        sparkLanesStepper?.integerValue = lanes > 0 ? lanes
            : min(DocksideSettings.sparkLaneRange.upperBound, max(DocksideSettings.sparkLaneRange.lowerBound, reported ?? 4))
        sparkLanesCaption?.stringValue = Self.lanesCaption(setting: lanes, reported: reported)
        let minutes = settings.sparkHistoryMinutes
        sparkHistorySlider?.integerValue = minutes
        sparkHistoryLabel?.stringValue = DocksideSettings.historyShort(minutes)
        let on = settings.enabled(.spark)
        for view in sparkRows { view.alphaValue = on ? 1 : 0.45 }
        sparkLanesPicker?.isEnabled = on
        sparkLanesStepper?.isEnabled = on
        sparkHistorySlider?.isEnabled = on
    }

    static func lanesCaption(setting: Int, reported: Int?) -> String {
        guard setting > 0 else {
            return reported.map { "Auto follows the lanes the Spark reports (\($0) now). Pick a number to show a fixed count." }
                ?? "Auto follows the lanes the Spark reports. Pick a number to show a fixed count."
        }
        guard let reported else { return "Showing \(setting) lanes." }
        if setting == reported { return "Showing \(setting) lanes, the same as the Spark reports." }
        if setting > reported {
            return "Showing \(setting) lanes; the Spark reports \(reported), so the extra lanes show as idle."
        }
        return "Showing \(setting) of \(reported) lanes; busy sessions past lane \(setting) count toward the +N waiting badge."
    }

    private func build(_ window: NSWindow) {
        let split = NSSplitViewController()
        let navigation = NSViewController()
        navigation.view = NSView()
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 4
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        navigation.view.addSubview(sidebar)
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: navigation.view.topAnchor, constant: 14),
            sidebar.leadingAnchor.constraint(equalTo: navigation.view.leadingAnchor, constant: 6),
            sidebar.trailingAnchor.constraint(equalTo: navigation.view.trailingAnchor, constant: -6)
        ])
        for section in Section.allCases {
            let button = SettingsSidebarButton(title: section.title, target: self, action: #selector(switchSection(_:)))
            button.setButtonType(.onOff)
            button.isBordered = false
            button.alignment = .left
            button.attributedTitle = NSAttributedString(string: section.title, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ])
            button.imagePosition = .imageLeading
            button.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: nil)
            button.contentTintColor = .secondaryLabelColor
            button.tag = section.rawValue
            addFullWidth(button, to: sidebar)
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            sidebarButtons.append(button)
        }
        let item = NSSplitViewItem(sidebarWithViewController: navigation)
        item.minimumThickness = 155
        item.maximumThickness = 175
        item.canCollapse = false
        split.addSplitViewItem(item)

        sections.view = scroll
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let document = FlippedSettingsView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        page.orientation = .vertical
        page.alignment = .leading
        page.spacing = 13
        page.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(page)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            page.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            page.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            page.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
            page.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -18)
        ])
        split.addSplitViewItem(NSSplitViewItem(viewController: sections))
        split.splitView.setPosition(160, ofDividerAt: 0)
        window.contentViewController = split
        showSection(.general)
    }

    @objc private func switchSection(_ sender: NSButton) {
        guard let section = Section(rawValue: sender.tag) else { return }
        window?.makeFirstResponder(nil)
        showSection(section)
    }

    private func showSection(_ section: Section) {
        currentSection = section
        for button in sidebarButtons { button.state = button.tag == section.rawValue ? .on : .off }
        for child in page.arrangedSubviews { child.removeFromSuperview() }
        feedField = nil
        // The field is refilled with the saved URL, so an error about unsaved text no longer applies.
        feedValidationError = nil
        feedStatus = nil
        feedAccountsField = nil
        cadencePicker = nil
        organizationField = nil
        accountRows = nil
        liveViews = [:]
        themePicker = nil
        unitPicker = nil
        loginSwitch = nil
        loginStatus = nil
        sparkLanesPicker = nil
        sparkLanesStepper = nil
        sparkLanesCaption = nil
        sparkHistorySlider = nil
        sparkHistoryLabel = nil
        sparkRows = []
        let heading = NSTextField(labelWithString: section.title)
        heading.font = .systemFont(ofSize: 21, weight: .bold)
        addFullWidth(heading, to: page)
        switch section {
        case .general: buildGeneral()
        case .accounts: buildAccounts()
        case .appearance:
            let picker = popup(DocksideTheme.allCases.map(\.title), action: #selector(changeTheme(_:)))
            themePicker = picker
            addFullWidth(box("Theme", rows: [row("Dockside theme", picker)]), to: page)
        case .resources:
            addFullWidth(box("Gauges", rows: [.cpu, .gpu, .ram, .temperature].map(toggleRow)), to: page)
            let picker = popup(TemperatureUnit.allCases.map(\.menuTitle), action: #selector(changeUnit(_:)))
            unitPicker = picker
            addFullWidth(box("Effects and Units",
                             rows: [toggleRow(.comet), toggleRow(.peak), row("Temperature Unit", picker)]), to: page)
        }
        syncMenuSelections()
        scroll.contentView.scroll(to: .zero)
        updateLiveTimer()
    }

    private func buildGeneral() {
        addFullWidth(box("Monitoring", rows: [.aiUsage, .systemStats, .spark].map(toggleRow)
                         + [sparkLanesRow(), sparkHistoryRow()]), to: page)
        let login = NSSwitch()
        login.setAccessibilityLabel("Launch at Login")
        login.target = self
        login.action = #selector(changeLogin(_:))
        loginSwitch = login
        let status = caption("")
        status.isHidden = true
        loginStatus = status
        let alignment = popup(DockAlignment.allCases.map(\.title), action: #selector(changeAlignment(_:)))
        alignment.selectItem(at: DockAlignment.allCases.firstIndex(of: settings.alignment) ?? 0)
        addFullWidth(box("Startup and Placement",
                         rows: [row("Launch at Login", login), status, row("Dock Alignment", alignment)]), to: page)
    }

    private func sparkLanesRow() -> NSStackView {
        let picker = NSPopUpButton()
        picker.target = self
        picker.action = #selector(changeSparkLanes(_:))
        picker.setAccessibilityLabel("Spark Lanes")
        sparkLanesPicker = picker
        let stepper = NSStepper()
        stepper.minValue = Double(DocksideSettings.sparkLaneRange.lowerBound)
        stepper.maxValue = Double(DocksideSettings.sparkLaneRange.upperBound)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(stepSparkLanes(_:))
        stepper.setAccessibilityLabel("Spark Lanes stepper")
        sparkLanesStepper = stepper
        let controls = NSStackView(views: [picker, stepper])
        controls.spacing = 6
        controls.alignment = .centerY
        let note = caption("")
        sparkLanesCaption = note
        let group = NSStackView(views: [row("Spark Lanes", controls), note])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 4
        group.arrangedSubviews.forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        group.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true }
        sparkRows.append(group)
        return group
    }

    private func sparkHistoryRow() -> NSStackView {
        let slider = NSSlider(value: Double(settings.sparkHistoryMinutes),
                              minValue: Double(DocksideSettings.sparkHistoryRange.lowerBound),
                              maxValue: Double(DocksideSettings.sparkHistoryRange.upperBound),
                              target: self, action: #selector(changeSparkHistory(_:)))
        slider.numberOfTickMarks = 8
        slider.allowsTickMarkValuesOnly = true
        slider.setAccessibilityLabel("Spark History")
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: 140).isActive = true
        sparkHistorySlider = slider
        let value = NSTextField(labelWithString: DocksideSettings.historyShort(settings.sparkHistoryMinutes))
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        value.alignment = .right
        value.translatesAutoresizingMaskIntoConstraints = false
        value.widthAnchor.constraint(equalToConstant: 56).isActive = true
        sparkHistoryLabel = value
        let controls = NSStackView(views: [slider, value])
        controls.spacing = 8
        controls.alignment = .centerY
        let note = caption("Length of the Spark tok/s chart (\(DocksideSettings.historyShort(DocksideSettings.sparkHistoryDefault)) default, up to \(DocksideSettings.historyShort(DocksideSettings.sparkHistoryRange.upperBound))).")
        let group = NSStackView(views: [row("Spark History", controls), note])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 4
        group.arrangedSubviews.forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        group.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true }
        sparkRows.append(group)
        return group
    }

    @objc private func changeSparkLanes(_ sender: NSPopUpButton) {
        settings.setSparkLanes(sender.selectedItem?.tag ?? 0)
        syncSparkRows()
        onChange()
    }

    @objc private func stepSparkLanes(_ sender: NSStepper) {
        settings.setSparkLanes(sender.integerValue)
        syncSparkRows()
        onChange()
    }

    @objc private func changeSparkHistory(_ sender: NSSlider) {
        settings.setSparkHistoryMinutes(sender.integerValue)
        syncSparkRows()
        onChange()
    }

    private func buildAccounts() {
        let url = NSTextField(string: settings.defaults.string(forKey: "UsageFeedURL") ?? "")
        url.placeholderString = "Optional HTTP or HTTPS URL"
        url.setAccessibilityLabel("Usage Feed URL")
        url.target = self
        url.action = #selector(applyFeed)
        url.delegate = self
        url.cell?.sendsActionOnEndEditing = false
        feedField = url
        let apply = NSButton(title: "Apply", target: self, action: #selector(applyFeed))
        let clear = NSButton(title: "Clear", target: self, action: #selector(clearFeed))
        let feedButtons = NSStackView(views: [apply, clear])
        feedButtons.setHuggingPriority(.required, for: .horizontal)
        let feedEditor = NSStackView(views: [url, feedButtons])
        feedEditor.orientation = .horizontal
        feedEditor.spacing = 8
        let status = caption("")
        feedStatus = status

        let names = NSTextField(string: UsageClient.feedAccountNames(in: settings.defaults).joined(separator: ", "))
        names.placeholderString = "Claude, Codex, Gemini"
        names.setAccessibilityLabel("Feed Accounts")
        names.target = self
        names.action = #selector(applyFeedAccounts)
        names.cell?.sendsActionOnEndEditing = false
        feedAccountsField = names
        let applyNames = NSButton(title: "Apply", target: self, action: #selector(applyFeedAccounts))
        applyNames.setAccessibilityLabel("Apply Feed Accounts")
        applyNames.setContentHuggingPriority(.required, for: .horizontal)
        let namesEditor = NSStackView(views: [names, applyNames])
        namesEditor.orientation = .horizontal
        namesEditor.spacing = 8
        let namesTitle = NSTextField(labelWithString: "Feed Accounts")
        let namesNote = caption("Comma-separated names the feed supplies, such as Claude, Bryten, Codex, Gemini.")
        let namesGroup = NSStackView(views: [namesTitle, namesEditor, namesNote])
        namesGroup.orientation = .vertical
        namesGroup.alignment = .leading
        namesGroup.spacing = 4
        namesGroup.arrangedSubviews.forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        namesGroup.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: namesGroup.widthAnchor).isActive = true }
        addFullWidth(box("Usage Feed", rows: [feedEditor, status, namesGroup]), to: page)

        let accounts = NSStackView()
        accounts.orientation = .vertical
        accounts.alignment = .leading
        accounts.spacing = 8
        accountRows = accounts
        addFullWidth(box("Accounts", rows: [accounts]), to: page)

        let cadence = popup(PollingCadence.allCases.map(\.title), action: #selector(changeCadence(_:)))
        cadence.setAccessibilityLabel("Polling Cadence")
        cadencePicker = cadence
        let cadenceNote = caption("The first number is how often the feed, Claude cache and T3 logs refresh. "
                                  + "The second is how often the Codex and agy command-line tools run.")
        addFullWidth(box("Refresh Interval", rows: [row("Polling Cadence", cadence), cadenceNote]), to: page)
        refreshAccounts()
    }

    /// Rebuilds the account rows and any open drawers. Live ages and pills update in place without a rebuild.
    private func refreshAccounts() {
        guard let accountRows else { return }
        for child in accountRows.arrangedSubviews { child.removeFromSuperview() }
        organizationField = nil
        liveViews = [:]
        let accounts = settings.accounts()
        for (index, account) in accounts.enumerated() {
            addFullWidth(accountBlock(account, index: index, count: accounts.count), to: accountRows)
        }
        refreshLive()
    }

    private func accountBlock(_ account: DocksideSettings.Account, index: Int, count: Int) -> NSStackView {
        let expanded = expandedAccounts.contains(account.key)
        let disclosure = NSButton(title: expanded ? "▾" : "▸", target: self, action: #selector(toggleDrawer(_:)))
        disclosure.isBordered = false
        disclosure.font = .systemFont(ofSize: 13)
        disclosure.identifier = NSUserInterfaceItemIdentifier(account.key)
        disclosure.setAccessibilityLabel("\(expanded ? "Collapse" : "Expand") \(account.name)")
        disclosure.setContentHuggingPriority(.required, for: .horizontal)
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        disclosure.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let check = NSButton(checkboxWithTitle: account.name, target: self, action: #selector(changeAccount(_:)))
        check.identifier = NSUserInterfaceItemIdentifier(account.key)
        check.state = settings.accountEnabled(account.key) ? .on : .off
        check.setContentHuggingPriority(.defaultLow, for: .horizontal)
        check.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let (pillBox, pillLabel) = makePill()
        let age = NSTextField(labelWithString: "—")
        age.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        age.textColor = .secondaryLabelColor
        age.alignment = .right
        age.translatesAutoresizingMaskIntoConstraints = false
        age.widthAnchor.constraint(equalToConstant: 34).isActive = true
        let up = moveButton(account, direction: -1, enabled: index > 0)
        let down = moveButton(account, direction: 1, enabled: index + 1 < count)
        let header = NSStackView(views: [disclosure, check, pillBox, age, up, down])
        header.alignment = .centerY
        header.spacing = 6
        let views = AccountLiveViews(pillBox: pillBox, pill: pillLabel, age: age)
        liveViews[account.key] = views
        let block = NSStackView(views: [header])
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
        if expanded {
            let drawer = accountDrawer(account, views: views)
            block.addArrangedSubview(drawer)
            drawer.translatesAutoresizingMaskIntoConstraints = false
            drawer.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
        }
        return block
    }

    private func makePill() -> (NSBox, NSTextField) {
        let pill = NSBox()
        pill.boxType = .custom
        pill.borderWidth = 0
        pill.cornerRadius = 8
        pill.contentViewMargins = .zero
        pill.titlePosition = .noTitle
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        if let content = pill.contentView {
            content.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: content.topAnchor, constant: 2),
                label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -2)
            ])
        }
        pill.widthAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)
        return (pill, label)
    }

    private func accountDrawer(_ account: DocksideSettings.Account, views: AccountLiveViews) -> NSStackView {
        let drawer = NSStackView()
        drawer.orientation = .vertical
        drawer.alignment = .leading
        drawer.spacing = 6
        drawer.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 2, right: 0)
        let feedUsable = settings.availableSources(for: account.key).contains(.feed)
        let enabled = settings.enabledSources(for: account.key)
        for source in DocksideSettings.candidateSources(for: account.key) {
            let check = NSButton(checkboxWithTitle: source.title, target: self, action: #selector(changeSource(_:)))
            check.identifier = NSUserInterfaceItemIdentifier("\(account.key)|\(source.rawValue)")
            check.setAccessibilityLabel("\(account.name) \(source.title)")
            let usable = source != .feed || feedUsable
            check.isEnabled = usable
            check.state = usable && enabled.contains(source) ? .on : .off
            let age = NSTextField(labelWithString: "—")
            age.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            age.textColor = .secondaryLabelColor
            age.alignment = .right
            views.sourceAges[source] = age
            views.unavailable[source] = usable ? nil : "Not set up"
            let line = NSStackView(views: [check, NSView(), age])
            line.alignment = .centerY
            line.spacing = 8
            drawer.addArrangedSubview(line)
            line.translatesAutoresizingMaskIntoConstraints = false
            line.widthAnchor.constraint(equalTo: drawer.widthAnchor, constant: -26).isActive = true
        }
        if account.key == "claude" {
            let org = NSTextField(string: settings.defaults.string(forKey: "ClaudeOrganizationID") ?? "")
            org.placeholderString = "Optional"
            org.setAccessibilityLabel("Claude Organization ID")
            org.delegate = self
            org.target = self
            org.action = #selector(commitOrganization)
            organizationField = org
            let label = NSTextField(labelWithString: "Claude Organization ID")
            let line = NSStackView(views: [label, org])
            line.alignment = .centerY
            line.spacing = 8
            org.setContentHuggingPriority(.defaultLow, for: .horizontal)
            drawer.addArrangedSubview(line)
            line.translatesAutoresizingMaskIntoConstraints = false
            line.widthAnchor.constraint(equalTo: drawer.widthAnchor, constant: -26).isActive = true
        }
        let note: String
        switch account.key {
        case "claude": note = "Merge rule: Freshest wins. Dockside reads no credentials."
        case "codex", "gemini": note = "Merge rule: Freshest wins."
        default: note = "Supplied by the configured Usage Feed."
        }
        let noteLabel = caption(note)
        drawer.addArrangedSubview(noteLabel)
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.widthAnchor.constraint(equalTo: drawer.widthAnchor, constant: -26).isActive = true
        return drawer
    }

    /// "12s", "4m", "3h", "2d"; a dash when there is no reading.
    static func ageText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86400)d"
    }

    /// The pill text for an account: its active source, "No source" when none is on, "No data" while waiting.
    func pillText(for key: String) -> String {
        if settings.activeSources(for: key).isEmpty { return "No source" }
        if let status = sourceStatus()?.accounts[key], let active = status.activeSource,
           settings.activeSources(for: key).contains(active) { return active.pillTitle }
        return "No data"
    }

    /// Updates pills, ages and the feed line in place, so typing in a drawer is never interrupted.
    func refreshLive() {
        updateFeedStatus()
        let snapshot = sourceStatus()
        let now = Date()
        for (key, views) in liveViews {
            let text = pillText(for: key)
            views.pill.stringValue = text
            let live = text != "No source" && text != "No data"
            views.pillBox.fillColor = live ? NSColor.controlAccentColor.withAlphaComponent(0.2)
                : NSColor.tertiaryLabelColor.withAlphaComponent(0.16)
            views.pill.textColor = live ? .labelColor : .secondaryLabelColor
            let status = snapshot?.accounts[key]
            views.age.stringValue = live ? Self.ageText(status?.activeObservedAt, now: now) : "—"
            for (source, label) in views.sourceAges {
                label.stringValue = views.unavailable[source]
                    ?? Self.ageText(status?.perSourceObservedAt[source], now: now)
            }
        }
    }

    func sourceStatusChanged() { refreshLive() }

    private var accountsOnScreen: Bool {
        guard let window, window.isVisible, occlusionState(window).contains(.visible) else { return false }
        return currentSection == .accounts
    }

    private func updateLiveTimer() {
        if accountsOnScreen {
            guard liveTimer == nil else { return }
            refreshLive()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Ordering a window out posts no immediate notification, so each tick checks too.
                    if self.accountsOnScreen { self.refreshLive() } else { self.stopLiveTimer() }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            liveTimer = timer
        } else {
            stopLiveTimer()
        }
    }

    private func stopLiveTimer() {
        liveTimer?.invalidate()
        liveTimer = nil
    }

    var isLiveTimerRunning: Bool { liveTimer?.isValid == true }

    private func moveButton(_ account: DocksideSettings.Account, direction: Int, enabled: Bool) -> NSButton {
        let title = direction < 0 ? "Up" : "Down"
        let button = NSButton(title: title, target: self, action: #selector(moveAccount(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.identifier = NSUserInterfaceItemIdentifier(account.key)
        button.setAccessibilityLabel("Move \(account.name) \(title.lowercased())")
        button.tag = direction
        button.isEnabled = enabled
        return button
    }

    private func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func box(_ title: String, rows: [NSView]) -> NSBox {
        let box = NSBox()
        box.title = title
        box.contentViewMargins = .zero
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        for row in rows { addFullWidth(row, to: stack) }
        if let content = box.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 9),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -9)
            ])
        }
        return box
    }

    private func row(_ title: String, _ control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        let stack = NSStackView(views: [label, NSView(), control])
        stack.alignment = .centerY
        stack.spacing = 8
        control.setContentHuggingPriority(.required, for: .horizontal)
        return stack
    }

    private func caption(_ title: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: title)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func toggleRow(_ toggle: DocksideSettings.Toggle) -> NSStackView {
        let control = NSSwitch()
        control.identifier = NSUserInterfaceItemIdentifier(toggle.rawValue)
        control.setAccessibilityLabel(toggle.title)
        control.target = self
        control.action = #selector(changeToggle(_:))
        control.state = settings.enabled(toggle) ? .on : .off
        return row(toggle.title, control)
    }

    private func popup(_ titles: [String], action: Selector) -> NSPopUpButton {
        let picker = NSPopUpButton()
        picker.addItems(withTitles: titles)
        picker.target = self
        picker.action = action
        return picker
    }

    @objc private func changeToggle(_ sender: NSSwitch) {
        guard let key = sender.identifier?.rawValue, let toggle = DocksideSettings.Toggle(rawValue: key) else { return }
        settings.set(toggle, enabled: sender.state == .on)
        syncSparkRows()
        onChange()
    }

    @objc private func changeLogin(_ sender: NSSwitch) {
        let success = onLogin(sender.state == .on)
        sender.state = loginEnabled() ? .on : .off
        loginStatus?.stringValue = "Review Launch at Login in System Settings → General → Login Items & Extensions."
        loginStatus?.isHidden = success
    }

    @objc private func changeAlignment(_ sender: NSPopUpButton) {
        let options = DockAlignment.allCases
        guard options.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.defaults.set(options[sender.indexOfSelectedItem].rawValue, forKey: DocksideSettings.alignmentKey)
        onChange()
    }

    @objc private func changeTheme(_ sender: NSPopUpButton) {
        let options = DocksideTheme.allCases
        guard options.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.defaults.set(options[sender.indexOfSelectedItem].rawValue, forKey: DocksideSettings.themeKey)
        onChange()
    }

    @objc private func changeUnit(_ sender: NSPopUpButton) {
        let options = TemperatureUnit.allCases
        guard options.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.defaults.set(options[sender.indexOfSelectedItem].rawValue, forKey: TemperatureUnit.preferenceKey)
        onChange()
    }

    @objc private func applyFeed() {
        window?.makeFirstResponder(nil)
        let input = feedField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if input.isEmpty { clearFeed(); return }
        guard let url = UsageClient.validatedFeedURL(input) else {
            feedValidationError = "Enter a valid HTTP or HTTPS URL."
            updateFeedStatus()
            return
        }
        feedValidationError = nil
        settings.defaults.set(url.absoluteString, forKey: "UsageFeedURL")
        onChange()
        refreshAccounts()
        updateFeedStatus()
    }

    @objc private func clearFeed() {
        window?.makeFirstResponder(nil)
        settings.defaults.removeObject(forKey: "UsageFeedURL")
        feedValidationError = nil
        feedField?.stringValue = ""
        onChange()
        refreshAccounts()
        updateFeedStatus()
    }

    private func updateFeedStatus() {
        if let feedValidationError {
            feedStatus?.stringValue = feedValidationError
            return
        }
        guard UsageClient.feedURL(in: settings.defaults) != nil else {
            feedStatus?.stringValue = "Local only. Uses supported apps on this Mac."
            return
        }
        let snapshot = sourceStatus()
        let count = snapshot?.feedAccountCount ?? UsageClient.feedAccountNames(in: settings.defaults).count
        let accounts = count == 1 ? "1 feed account" : "\(count) feed accounts"
        guard let updated = snapshot?.feedLastUpdatedAt else {
            feedStatus?.stringValue = "Connecting · \(accounts)"
            return
        }
        let age = Self.ageText(updated)
        feedStatus?.stringValue = snapshot?.feedConnected == true
            ? "Connected · \(accounts) · updated \(age) ago"
            : "Offline · \(accounts) · last updated \(age) ago"
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === organizationField { commitOrganization() }
        if notification.object as? NSTextField === feedField, feedValidationError != nil {
            feedValidationError = nil
            updateFeedStatus()
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if notification.object as? NSTextField === organizationField { commitOrganization() }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateLiveTimer() }
    func windowDidMiniaturize(_ notification: Notification) { updateLiveTimer() }
    func windowDidDeminiaturize(_ notification: Notification) { updateLiveTimer() }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
        stopLiveTimer()
    }

    @objc private func commitOrganization() {
        guard let field = organizationField else { return }
        let value = (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != (settings.defaults.string(forKey: "ClaudeOrganizationID") ?? "") else { return }
        if value.isEmpty { settings.defaults.removeObject(forKey: "ClaudeOrganizationID") }
        else { settings.defaults.set(value, forKey: "ClaudeOrganizationID") }
        onChange()
    }

    @objc private func changeAccount(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        settings.setAccount(key, enabled: sender.state == .on)
        onChange()
    }

    @objc private func toggleDrawer(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        window?.makeFirstResponder(nil)
        if !expandedAccounts.insert(key).inserted { expandedAccounts.remove(key) }
        refreshAccounts()
    }

    @objc private func changeSource(_ sender: NSButton) {
        let parts = (sender.identifier?.rawValue ?? "").split(separator: "|").map(String.init)
        guard parts.count == 2, let source = UsageSource(rawValue: parts[1]) else { return }
        settings.setSource(source, enabled: sender.state == .on, for: parts[0])
        refreshLive()
        onChange()
    }

    @objc private func changeCadence(_ sender: NSPopUpButton) {
        let options = PollingCadence.allCases
        guard options.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.setPollingCadence(options[sender.indexOfSelectedItem])
        onChange()
    }

    @objc private func applyFeedAccounts() {
        window?.makeFirstResponder(nil)
        let names = (feedAccountsField?.stringValue ?? "").split(separator: ",").map(String.init)
        settings.setFeedAccountNames(names)
        feedAccountsField?.stringValue = UsageClient.feedAccountNames(in: settings.defaults).joined(separator: ", ")
        refreshAccounts()
        onChange()
    }

    @objc private func moveAccount(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        settings.moveAccount(key, by: sender.tag)
        refreshAccounts()
        onChange()
    }
}

/// The labels of one account row that change as readings arrive.
@MainActor
private final class AccountLiveViews {
    let pillBox: NSBox
    let pill: NSTextField
    let age: NSTextField
    var sourceAges: [UsageSource: NSTextField] = [:]
    var unavailable: [UsageSource: String] = [:]

    init(pillBox: NSBox, pill: NSTextField, age: NSTextField) {
        self.pillBox = pillBox
        self.pill = pill
        self.age = age
    }
}

private final class FlippedSettingsView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsSidebarButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        if state == .on {
            NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }
}
