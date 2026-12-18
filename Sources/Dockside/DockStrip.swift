import AppKit
import ServiceManagement

enum DockButtonPresentation: String, Equatable {
    case button
    case desktopStrip
}

struct DockButton: Equatable {
    let provider: String
    let providerSession: String
    let buttonID: String
    let presentation: DockButtonPresentation
    var label: String
    var tooltip: String
    var enabled: Bool
    var toggled: Bool
    let symbol: String?
    let registrationOrder: Int
    var key: String { provider + "\u{0}" + buttonID }
}

@MainActor
final class DockButtonHost {
    private static let prefix = "com.dhrlabs.dockstrip.v1."
    private static let messageNames = ["discover", "register", "update", "remove", "result", "goodbye"]

    private struct PendingRequest {
        let provider: String
        let providerSession: String
        let buttonKey: String
        let expiresAt: TimeInterval
    }

    private let center = DistributedNotificationCenter.default()
    private let hostSession = UUID().uuidString
    private let isRunning: (String) -> Bool
    private let postNotification: (Notification.Name, [String: Any]) -> Void
    private let onButtonsChanged: ([DockButton]) -> Void
    private var observerTokens: [NSObjectProtocol] = []
    private var ackTimer: Timer?
    private var buttons: [String: DockButton] = [:]
    private var providerSessions: [String: String] = [:]
    private var retiredProviderSessions: [String: Set<String>] = [:]
    private var pendingRequests: [String: PendingRequest] = [:]
    private var nextRegistrationOrder = 0
    private var hostedKeys: Set<String> = []

    init(isRunning: @escaping (String) -> Bool = { bundleID in
        !bundleID.isEmpty && NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { !$0.isTerminated }
    }, postNotification: @escaping (Notification.Name, [String: Any]) -> Void = { name, info in
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: info,
                                                                     deliverImmediately: true)
    }, onButtonsChanged: @escaping ([DockButton]) -> Void) {
        self.isRunning = isRunning
        self.postNotification = postNotification
        self.onButtonsChanged = onButtonsChanged
    }

    func start() {
        for suffix in Self.messageNames {
            let token = center.addObserver(
                forName: Notification.Name(Self.prefix + suffix), object: nil, queue: .main
            ) { [weak self] notification in
                nonisolated(unsafe) let info = notification.userInfo ?? [:]
                MainActor.assumeIsolated { self?.receive(suffix, info) }
            }
            observerTokens.append(token)
        }
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.ackShownButtons() }
        }
        ackTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        sendHostReady()
        publishButtons()
    }

    func stop() {
        post("goodbye", ["protocol": 1, "hostSession": hostSession])
        ackTimer?.invalidate()
        ackTimer = nil
        observerTokens.forEach { center.removeObserver($0) }
        observerTokens.removeAll()
        pendingRequests.removeAll()
    }

    func setHostedButtons(_ keys: Set<String>) {
        let added = keys.subtracting(hostedKeys)
        hostedKeys = keys
        added.forEach(ack)
    }

    func invoke(_ key: String) {
        guard hostedKeys.contains(key), let button = buttons[key], button.enabled,
              !pendingRequests.values.contains(where: {
                  $0.buttonKey == key && $0.expiresAt > ProcessInfo.processInfo.systemUptime
              }) else { return }
        clearRequests(for: key)
        let requestID = UUID().uuidString
        pendingRequests[requestID] = PendingRequest(
            provider: button.provider, providerSession: button.providerSession, buttonKey: key,
            expiresAt: ProcessInfo.processInfo.systemUptime + 2
        )
        post("invoke", [
            "protocol": 1,
            "hostSession": hostSession,
            "provider": button.provider,
            "providerSession": button.providerSession,
            "buttonID": button.buttonID,
            "requestID": requestID
        ])
    }

    private func receive(_ suffix: String, _ info: [AnyHashable: Any]) {
        guard validProtocol(info["protocol"]) else { return }
        switch suffix {
        case "discover": receiveDiscover(info)
        case "register": receiveRegistration(info)
        case "update": receiveUpdate(info)
        case "remove": receiveRemoval(info)
        case "result": receiveResult(info)
        case "goodbye": receiveGoodbye(info)
        default: break
        }
    }

    private func receiveDiscover(_ info: [AnyHashable: Any]) {
        guard let provider = info["provider"] as? String,
              let session = info["providerSession"] as? String,
              UUID(uuidString: session) != nil, isRunning(provider) else { return }
        if retiredProviderSessions[provider, default: []].contains(session) {
            guard providerSessions[provider] == nil else { return }
            retiredProviderSessions[provider]?.remove(session)
        }
        if providerSessions[provider] != session {
            if providerSessions[provider] != nil { dropProvider(provider) }
            providerSessions[provider] = session
            publishButtons()
        }
        sendHostReady()
    }

    private func receiveRegistration(_ info: [AnyHashable: Any]) {
        guard let fields = parseButtonFields(info), isRunning(fields.provider) else { return }
        guard !retiredProviderSessions[fields.provider, default: []].contains(fields.providerSession) else { return }
        if let currentSession = providerSessions[fields.provider], currentSession != fields.providerSession {
            dropProvider(fields.provider)
        }
        providerSessions[fields.provider] = fields.providerSession
        let key = fields.provider + "\u{0}" + fields.buttonID
        let alreadyHosted = hostedKeys.contains(key)
        let order = buttons[key]?.registrationOrder ?? nextRegistrationOrder
        if buttons[key] == nil { nextRegistrationOrder += 1 }
        buttons[key] = DockButton(
            provider: fields.provider, providerSession: fields.providerSession,
            buttonID: fields.buttonID, presentation: fields.presentation,
            label: fields.label, tooltip: fields.tooltip, enabled: fields.enabled,
            toggled: fields.toggled, symbol: fields.symbol, registrationOrder: order
        )
        publishButtons()
        if alreadyHosted, hostedKeys.contains(key) { ack(key) }
    }

    private func receiveUpdate(_ info: [AnyHashable: Any]) {
        guard let fields = parseButtonFields(info), isRunning(fields.provider),
              providerSessions[fields.provider] == fields.providerSession else { return }
        let key = fields.provider + "\u{0}" + fields.buttonID
        guard var button = buttons[key], button.providerSession == fields.providerSession else { return }
        button.label = fields.label
        button.tooltip = fields.tooltip
        button.enabled = fields.enabled
        button.toggled = fields.toggled
        buttons[key] = button
        publishButtons()
    }

    private func receiveRemoval(_ info: [AnyHashable: Any]) {
        guard let provider = info["provider"] as? String,
              let session = info["providerSession"] as? String,
              UUID(uuidString: session) != nil,
              let buttonID = info["buttonID"] as? String,
              buttonID.hasPrefix(provider + "."), isRunning(provider),
              providerSessions[provider] == session else { return }
        let key = provider + "\u{0}" + buttonID
        buttons.removeValue(forKey: key)
        clearRequests(for: key)
        publishButtons()
    }

    private func receiveResult(_ info: [AnyHashable: Any]) {
        guard let provider = info["provider"] as? String,
              let session = info["providerSession"] as? String,
              UUID(uuidString: session) != nil,
              let buttonID = info["buttonID"] as? String,
              buttonID.hasPrefix(provider + "."),
              let requestID = info["requestID"] as? String,
              UUID(uuidString: requestID) != nil,
              let outcome = info["outcome"] as? String,
              ["ok", "unavailable", "error"].contains(outcome),
              let toggled = boolean(info["toggled"]),
              providerSessions[provider] == session,
              let request = pendingRequests[requestID], request.provider == provider,
              request.providerSession == session,
              let button = buttons[request.buttonKey], button.buttonID == buttonID
        else { return }
        finishRequest(requestID)
        var updated = button
        updated.toggled = toggled
        buttons[request.buttonKey] = updated
        publishButtons()
    }

    private func receiveGoodbye(_ info: [AnyHashable: Any]) {
        guard let session = info["providerSession"] as? String,
              UUID(uuidString: session) != nil,
              let provider = providerSessions.first(where: { $0.value == session })?.key,
              info["provider"] == nil || (info["provider"] as? String) == provider else { return }
        dropProvider(provider)
        publishButtons()
    }

    private func parseButtonFields(_ info: [AnyHashable: Any]) -> (
        provider: String, providerSession: String, buttonID: String,
        presentation: DockButtonPresentation, label: String, tooltip: String,
        enabled: Bool, toggled: Bool, symbol: String?
    )? {
        guard let provider = info["provider"] as? String,
              let providerSession = info["providerSession"] as? String,
              UUID(uuidString: providerSession) != nil,
              let buttonID = info["buttonID"] as? String,
              buttonID.hasPrefix(provider + "."),
              let presentationName = info["presentation"] as? String,
              let presentation = DockButtonPresentation(rawValue: presentationName),
              let label = info["label"] as? String,
              let tooltip = info["tooltip"] as? String,
              let enabled = boolean(info["enabled"]),
              let toggled = boolean(info["toggled"])
        else { return nil }
        let symbol = info["symbol"] as? String
        if info["symbol"] != nil && symbol == nil { return nil }
        return (provider, providerSession, buttonID, presentation, label, tooltip, enabled, toggled, symbol)
    }

    private func finishRequest(_ requestID: String) {
        pendingRequests.removeValue(forKey: requestID)
    }

    private func clearRequests(for key: String) {
        for requestID in pendingRequests.compactMap({ $0.value.buttonKey == key ? $0.key : nil }) {
            finishRequest(requestID)
        }
    }

    private func dropProvider(_ provider: String) {
        if let session = providerSessions[provider] {
            retiredProviderSessions[provider, default: []].insert(session)
        }
        let keys = buttons.values.filter { $0.provider == provider }.map(\.key)
        keys.forEach {
            buttons.removeValue(forKey: $0)
            clearRequests(for: $0)
        }
        providerSessions.removeValue(forKey: provider)
    }

    private func publishButtons() {
        onButtonsChanged(Array(buttons.values))
    }

    private func ackShownButtons() {
        var removedProvider = false
        for provider in Set(buttons.values.map(\.provider)) where !isRunning(provider) {
            dropProvider(provider)
            removedProvider = true
        }
        if removedProvider { publishButtons() }
        hostedKeys.forEach(ack)
    }

    private func ack(_ key: String) {
        guard let button = buttons[key] else { return }
        post("hostAck", [
            "protocol": 1,
            "hostSession": hostSession,
            "provider": button.provider,
            "buttonID": button.buttonID,
            "leaseSeconds": 10
        ])
    }

    private func sendHostReady() {
        post("hostReady", ["protocol": 1, "hostSession": hostSession])
    }

    private func post(_ suffix: String, _ userInfo: [String: Any]) {
        postNotification(Notification.Name(Self.prefix + suffix), userInfo)
    }

    private func validProtocol(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.intValue == 1 && number.doubleValue == 1
    }

    private func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

@MainActor
final class DockStripPanel: NSPanel {
    private let stripView = DockStripView()
    private var location: DockLocation?
    private var lastVisibleLocation: DockLocation?
    private var stage: DockStage?
    private var assumesHostableWhileHidden = false
    private var buttons: [DockButton] = []
    private(set) var hostedKeys: Set<String> = []
    var onInvoke: ((String) -> Void)?
    var onHostedButtonsChanged: ((Set<String>) -> Void)?
    var onStatsVisibilityChanged: ((Bool) -> Void)?
    private var showingStats = false
    private var statsEnabled = true
    private var alignment = DockAlignment.beside

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = stripView
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        stripView.onInvoke = { [weak self] key in self?.onInvoke?(key) }
        orderOut(nil)
    }

    func update(_ buttons: [DockButton]) {
        self.buttons = buttons
        if let location {
            apply(location)
        } else if let lastVisibleLocation {
            setHosted(layout(at: lastVisibleLocation).buttons)
        } else if assumesHostableWhileHidden {
            setHosted(buttons)
        }
    }

    func updateStats(_ reading: SystemStatsReading) { stripView.updateStats(reading) }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        stripView.setTheme(theme)
        if let location { apply(location) }
    }

    func setTemperatureUnit(_ unit: TemperatureUnit) { stripView.setTemperatureUnit(unit) }

    func setSettings(_ settings: DocksideSettings) {
        let enabled = settings.enabled(.systemStats)
        if statsEnabled != enabled { stage = nil }
        statsEnabled = enabled
        alignment = settings.alignment
        stripView.setSettings(settings)
        if let location { apply(location) }
        if !enabled { setStatsVisible(false) }
    }

    func place(at location: DockLocation) {
        if let previous = lastVisibleLocation,
           previous.orientation != location.orientation || previous.screenFrame != location.screenFrame
            || previous.backingScale != location.backingScale {
            stage = nil
        }
        self.location = location
        lastVisibleLocation = location
        apply(location)
    }

    func hideWhileDockHidden() {
        location = nil
        assumesHostableWhileHidden = true
        if lastVisibleLocation == nil { setHosted(buttons) }
        orderOut(nil)
    }

    /// Quit: hides the strip and the stats overlay with its hover panel, Esc monitors and timers.
    func stop() {
        location = nil
        orderOut(nil)
    }

    func hideDuringTrackingError() {
        location = nil
        orderOut(nil)
    }

    func hideBecauseDockUnavailable() {
        location = nil
        lastVisibleLocation = nil
        assumesHostableWhileHidden = false
        stage = nil
        setHosted([])
        orderOut(nil)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        stripView.visibilityChanged(reset: true)
        setStatsVisible(false)
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .rightMouseDown, let contentView else { return super.sendEvent(event) }
        DocksideContextMenu.popUp(with: event, for: contentView)
    }

    override func mouseDown(with event: NSEvent) {}
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func setHosted(_ buttons: [DockButton]) {
        let keys = Set(buttons.map(\.key))
        guard keys != hostedKeys else { return }
        hostedKeys = keys
        onHostedButtonsChanged?(keys)
    }

    private func setStatsVisible(_ visible: Bool) {
        guard showingStats != visible else { return }
        showingStats = visible
        onStatsVisibilityChanged?(visible)
    }

    private func layout(at location: DockLocation) -> StripLayout {
        let height = location.orientation == .bottom ? location.frame.height : location.frame.width
        let ordered = buttons.sorted { $0.registrationOrder < $1.registrationOrder }
        if location.orientation == .bottom {
            let available = location.screenFrame.maxX - location.frame.maxX - BubblePanel.dockGap - 4
            let normal = stripView.statsWidth(for: height, compact: false)
            if !statsEnabled || normal == 0 {
                return StripLayout.buttonsOnly(available: available, height: height, buttons: ordered)
            }
            return StripLayout.bottom(available: available, height: height, previous: stage, buttons: ordered,
                                      normal: normal, compact: stripView.statsWidth(for: height, compact: true))
        }
        return StripLayout.side(location: location, gap: BubblePanel.dockGap, buttons: ordered)
    }

    private func apply(_ location: DockLocation) {
        let layout = layout(at: location)
        stage = layout.stage
        setHosted(layout.buttons)
        let dock = location.frame
        let screen = location.screenFrame
        let side = location.orientation != .bottom
        let height = side ? dock.width : dock.height
        let width = layout.width(itemHeight: height)
        guard width > 0, height > 0 else { orderOut(nil); return }
        let x: CGFloat
        let y: CGFloat
        if side {
            let aligned = location.orientation == .left ? dock.minX : dock.maxX - width
            x = min(max(screen.minX, aligned), screen.maxX - width)
            y = dock.minY - BubblePanel.dockGap - height
        } else {
            let start = dock.maxX + BubblePanel.dockGap
            let free = max(0, screen.maxX - 4 - start - width)
            x = start + (alignment == .centered ? free / 2 : 0)
            y = location.plateY
        }
        let plate = location.snapped(CGRect(x: x, y: y, width: width, height: height))
        stripView.update(layout, height: height, orientation: location.orientation)
        if frame != plate { setFrame(plate, display: true) }
        stripView.layoutSubtreeIfNeeded()
        stripView.placeStats(at: location)
        if !isVisible { orderFrontRegardless() }
        stripView.visibilityChanged()
        setStatsVisible(layout.statsWidth > 0)
    }

    func refreshGlassAppearance() { stripView.refreshGlassAppearance() }
}

struct StripLayout {
    var stage: DockStage
    var statsWidth: CGFloat = 0
    var desktopWidth: CGFloat = 0
    var buttons: [DockButton] = []

    static func desktopWidth(for height: CGFloat) -> CGFloat { max(42, min(46, height * 0.78)) }

    func width(itemHeight: CGFloat) -> CGFloat {
        buttons.reduce(statsWidth) { $0 + ($1.presentation == .desktopStrip ? desktopWidth : itemHeight) }
    }

    static func fittingButtons(_ ordered: [DockButton], available: CGFloat, ordinaryWidth: CGFloat,
                               desktopWidth: CGFloat, reserved: CGFloat = 0) -> [DockButton] {
        // Give the outermost desktop control first claim on scarce space.
        let priority = ordered.filter { $0.presentation == .desktopStrip } + ordered.filter { $0.presentation == .button }
        var occupied = reserved
        return priority.filter { button in
            let width = button.presentation == .desktopStrip ? desktopWidth : ordinaryWidth
            guard width > 0, occupied + width <= available else { return false }
            occupied += width
            return true
        }
    }

    static func buttonsOnly(available: CGFloat, height: CGFloat, buttons: [DockButton]) -> Self {
        var best = Self(stage: .hidden)
        for desktop in [desktopWidth(for: height), 26, 22] {
            let fitted = fittingButtons(buttons, available: available, ordinaryWidth: height, desktopWidth: desktop)
            if fitted.count > best.buttons.count {
                best = Self(stage: .normal, desktopWidth: desktop, buttons: fitted)
            }
        }
        return best
    }

    static func side(location: DockLocation, gap: CGFloat, buttons: [DockButton]) -> Self {
        let height = location.frame.width
        guard location.frame.minY - gap - height >= location.screenFrame.minY else { return Self(stage: .hidden) }
        let desktop = desktopWidth(for: height)
        return Self(stage: .normal, desktopWidth: desktop,
                    buttons: fittingButtons(buttons, available: location.screenFrame.width,
                                            ordinaryWidth: height, desktopWidth: desktop))
    }

    static func bottom(available: CGFloat, height: CGFloat, previous: DockStage?, buttons: [DockButton],
                       normal: CGFloat, compact: CGFloat) -> Self {
        let hasDesktop = buttons.contains { $0.presentation == .desktopStrip }
        let desktop = hasDesktop ? desktopWidth(for: height) : 0
        let pinchedPlusDesktop: CGFloat = hasDesktop ? 26 : 0
        let pinchedDesktop: CGFloat = hasDesktop ? 22 : 0
        let pinchedPlusStats = min(94, max(84, 84 + height - 48))
        let candidates: [(DockStage, CGFloat, CGFloat, CGFloat)] = [
            (.normal, normal + desktop, normal, desktop),
            (.compact, compact + desktop, compact, desktop),
            (.pinchedPlus, pinchedPlusStats + pinchedPlusDesktop, pinchedPlusStats, pinchedPlusDesktop),
            (.pinched, 58 + pinchedDesktop, 58, pinchedDesktop),
            (.pinchedStatsOnly, 48, 48, 0),
            (.micro, 28, 24, 0)
        ]
        var best = Self(stage: .hidden)
        for (stage, minimum, stats, desktop) in candidates {
            guard DockStage.fitting(available, previous: previous, requirements: [(stage, minimum)]) == stage else { continue }
            let fitted = stage.rawValue >= DockStage.pinched.rawValue
                ? fittingButtons(buttons, available: available, ordinaryWidth: height, desktopWidth: desktop,
                                 reserved: stats) : []
            if best.stage == .hidden || fitted.count > best.buttons.count {
                best = Self(stage: stage, statsWidth: stats, desktopWidth: desktop, buttons: fitted)
            }
        }
        return best
    }
}

@MainActor
private final class DockStripView: NSView {
    private let content = NSView()
    private let backdrop: GlassBackdropView
    private let statsView = SystemStatsView()
    private var itemViews: [String: DockStripButton] = [:]
    private var stripLayout = StripLayout(stage: .hidden)
    private var itemHeight: CGFloat = 0
    private var orientation: DockOrientation = .bottom
    private var theme: DocksideTheme = .material
    var onInvoke: ((String) -> Void)?

    override init(frame frameRect: NSRect) {
        backdrop = GlassBackdropView(contentView: content, cornerRadius: BubblePanel.dockPlateCornerRadius)
        super.init(frame: frameRect)
        content.addSubview(statsView)
        addSubview(backdrop)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        let ordinary = stripLayout.buttons.filter { $0.presentation == .button }
        let desktop = stripLayout.buttons.filter { $0.presentation == .desktopStrip }
        let desktopFirst = orientation == .left
        let contentStart = desktopFirst ? CGFloat(desktop.count) * stripLayout.desktopWidth : 0
        let statsStart = contentStart + CGFloat(ordinary.count) * itemHeight
        let desktopStart = desktopFirst ? 0 : statsStart + stripLayout.statsWidth
        for (index, model) in ordinary.enumerated() {
            itemViews[model.key]?.frame = NSRect(x: contentStart + CGFloat(index) * itemHeight, y: 0,
                                                  width: itemHeight, height: bounds.height)
        }
        statsView.frame = NSRect(x: statsStart, y: 0, width: stripLayout.statsWidth, height: bounds.height)
        statsView.isHidden = stripLayout.statsWidth == 0
        for (index, model) in desktop.enumerated() {
            itemViews[model.key]?.frame = NSRect(x: desktopStart + CGFloat(index) * stripLayout.desktopWidth,
                                                  y: 0, width: stripLayout.desktopWidth, height: bounds.height)
        }
    }

    func update(_ layout: StripLayout, height: CGFloat, orientation: DockOrientation) {
        let separator = layout.statsWidth > 0
        let redrawButtons = height != itemHeight || separator != (stripLayout.statsWidth > 0)
            || layout.buttons != stripLayout.buttons
        if height != itemHeight || orientation != self.orientation || layout.buttons.map(\.key) != stripLayout.buttons.map(\.key)
            || layout.statsWidth != stripLayout.statsWidth || layout.desktopWidth != stripLayout.desktopWidth {
            needsLayout = true
        }
        stripLayout = layout
        itemHeight = height
        self.orientation = orientation
        guard redrawButtons else { return }
        let keys = Set(layout.buttons.map(\.key))
        for key in itemViews.keys where !keys.contains(key) {
            itemViews.removeValue(forKey: key)?.removeFromSuperview()
        }
        var needsSeparator = separator
        for model in layout.buttons {
            let item = itemViews[model.key] ?? DockStripButton()
            if item.superview == nil {
                item.onInvoke = { [weak self] key in self?.onInvoke?(key) }
                content.addSubview(item)
                itemViews[model.key] = item
            }
            let divider = model.presentation == .desktopStrip && needsSeparator
            if divider { needsSeparator = false }
            item.update(model, itemHeight: height, showsDivider: divider)
        }
    }

    func statsWidth(for height: CGFloat, compact: Bool) -> CGFloat { statsView.width(for: height, compact: compact) }

    func setSettings(_ settings: DocksideSettings) { statsView.setSettings(settings) }

    func updateStats(_ reading: SystemStatsReading) {
        statsView.update(reading)
        statsView.needsDisplay = true
    }

    func placeStats(at location: DockLocation) {
        statsView.setStage(stripLayout.stage, location: location)
    }

    func setTheme(_ theme: DocksideTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        backdrop.setTheme(theme)
        statsView.setTheme(theme)
    }

    func setTemperatureUnit(_ unit: TemperatureUnit) { statsView.setTemperatureUnit(unit) }
    func refreshGlassAppearance() {
        backdrop.refreshAppearance()
        statsView.refreshGlassAppearance()
    }
    func visibilityChanged(reset: Bool = false) { statsView.visibilityChanged(reset: reset) }
}

@MainActor
private final class DockStripButton: NSButton {
    private var model: DockButton?
    private var hovered = false
    var onInvoke: ((String) -> Void)?
    private var showsDivider = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setButtonType(.momentaryPushIn)
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        target = self
        action = #selector(activate)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    func update(_ model: DockButton, itemHeight: CGFloat, showsDivider: Bool) {
        self.model = model
        self.showsDivider = showsDivider
        isEnabled = model.enabled
        toolTip = model.tooltip.isEmpty ? nil : model.tooltip
        setAccessibilityLabel(model.label)
        setAccessibilityValue(NSNumber(value: model.toggled))
        if model.presentation == .button {
            let symbol = NSImage(systemSymbolName: model.symbol ?? "circle", accessibilityDescription: model.label)
            let size = max(12, min(itemHeight * 0.46, 28))
            image = symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .regular))
            contentTintColor = isEnabled ? .labelColor : .secondaryLabelColor
        } else {
            let symbol = NSImage(systemSymbolName: model.symbol ?? "rectangle.on.rectangle",
                                 accessibilityDescription: model.label)
            let size = max(12, min(17, itemHeight * 0.3))
            image = symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))
            contentTintColor = isEnabled ? .labelColor : .secondaryLabelColor
        }
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let model else { return }
        let palette = docksidePalette
        if showsDivider {
            palette.border.setFill()
            NSRect(x: 0, y: 10, width: 0.5, height: max(0, bounds.height - 20)).fill()
        }
        if model.toggled || (hovered && model.enabled) {
            let rect = bounds.insetBy(dx: min(5, bounds.width * 0.15), dy: 5)
            let radius = min(8, rect.width / 2)
            let highlight = model.toggled ? palette.track : palette.buttonHighlight
            highlight.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        super.draw(dirtyRect)
    }

    @objc private func activate() {
        guard isEnabled, let key = model?.key else { return }
        onInvoke?(key)
    }
}

@MainActor
enum DocksideContextMenu {
    static func popUp(with event: NSEvent, for view: NSView) {
        let menu = NSMenu()
        let delegate = NSApp.delegate as? AppDelegate
        let settings = menu.addItem(withTitle: "Settings…", action: #selector(AppDelegate.openSettings(_:)), keyEquivalent: ",")
        settings.target = delegate
        menu.addItem(.separator())
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(AppDelegate.toggleOpenAtLogin(_:)),
                                 keyEquivalent: "")
        login.target = delegate
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let theme = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        for option in DocksideTheme.allCases {
            let item = NSMenuItem(title: option.title,
                                  action: #selector(AppDelegate.selectTheme(_:)), keyEquivalent: "")
            item.target = delegate
            item.representedObject = option.rawValue
            item.state = delegate?.selectedTheme == option ? .on : .off
            themeMenu.addItem(item)
        }
        theme.submenu = themeMenu
        menu.addItem(theme)
        let temperature = NSMenuItem(title: "Temperature Unit", action: nil, keyEquivalent: "")
        let temperatureMenu = NSMenu()
        for option in TemperatureUnit.allCases {
            let item = temperatureMenu.addItem(withTitle: option.menuTitle,
                action: #selector(AppDelegate.selectTemperatureUnit(_:)), keyEquivalent: "")
            item.target = delegate
            item.representedObject = option.rawValue
            item.state = delegate?.selectedTemperatureUnit == option ? .on : .off
        }
        temperature.submenu = temperatureMenu
        menu.addItem(temperature)
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Dockside", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}
