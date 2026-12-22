import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: BubblePanel!
    private var stripPanel: DockStripPanel!
    private var buttonHost: DockButtonHost!
    private var dockTracker: DockTracker!
    private var usagePoller: UsagePoller!
    private var systemStatsPoller: SystemStatsPoller!
    private let settings = DocksideSettings()
    private var settingsWindow: SettingsWindowController?
    var selectedTheme: DocksideTheme { settings.theme }
    var selectedTemperatureUnit: TemperatureUnit { settings.unit }
    private var localeObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screensAsleep = false
    private var dockState: DockState = .unavailable
    private var sourceStatus: UsageSourceSnapshot?

    private static let loginRegistrationAttemptedKey = "DocksideLoginRegistrationAttempted"
    private static let launchAtLoginKey = "DocksideLaunchAtLogin"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        registerLoginItemOnFirstLaunch()
        installMainMenu()
        panel = BubblePanel()
        stripPanel = DockStripPanel()
        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stripPanel.setTemperatureUnit(self.selectedTemperatureUnit)
            }
        }
        panel.onGlassAppearanceRefresh = { [weak stripPanel = self.stripPanel] in
            stripPanel?.refreshGlassAppearance()
        }
        stripPanel.onInvoke = { [weak self] key in self?.buttonHost.invoke(key) }
        buttonHost = DockButtonHost { [weak self] buttons in self?.stripPanel.update(buttons) }
        stripPanel.onHostedButtonsChanged = { [weak self] keys in self?.buttonHost.setHostedButtons(keys) }
        panel.onOpenSparkSettings = { [weak self] in self?.showSettings(section: .general) }
        usagePoller = UsagePoller(onSpark: { [weak self] status in
            self?.panel.updateSpark(status)
            self?.settingsWindow?.syncSparkRows()
        }, onSourceStatus: { [weak self] snapshot in
            self?.sourceStatus = snapshot
            self?.settingsWindow?.sourceStatusChanged()
        }) { [weak self] readings in
            guard let self else { return }
            self.panel.update(readings, feed: UsageClient.feedURL(in: self.settings.defaults)?.absoluteString,
                              claudeOrganizationID: UsageClient.claudeOrganizationID(in: self.settings.defaults))
        }
        systemStatsPoller = SystemStatsPoller { [weak self] reading in
            self?.stripPanel.updateStats(reading)
        }
        stripPanel.onStatsVisibilityChanged = { [weak self] visible in
            if visible { self?.systemStatsPoller.start() } else { self?.systemStatsPoller.stop() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true),
                               (NSWorkspace.screensDidWakeNotification, false)] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.screensAsleep = asleep
                    self.applyDockState()
                }
            })
        }
        dockTracker = DockTracker { [weak self] state in
            guard let self else { return }
            self.dockState = state
            self.applyDockState()
        }
        applySettings()
        dockTracker.start()
        buttonHost.start()
    }

    private func applyDockState() {
        if screensAsleep {
            stripPanel.hideDuringTrackingError()
            panel.place(leftOf: nil)
            return
        }
        switch dockState {
        case .visible(let location):
            stripPanel.place(at: location)
            panel.place(leftOf: settings.enabled(.aiUsage) ? location : nil)
        case .hidden:
            stripPanel.hideWhileDockHidden()
            panel.place(leftOf: nil)
        case .indeterminate:
            stripPanel.hideDuringTrackingError()
            panel.place(leftOf: nil)
        case .unavailable:
            stripPanel.hideBecauseDockUnavailable()
            panel.place(leftOf: nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        usagePoller?.stop()
        systemStatsPoller?.stop()
        dockTracker?.stop()
        buttonHost?.stop()
        panel?.stop()
        stripPanel?.stop()
        if let localeObserver { NotificationCenter.default.removeObserver(localeObserver) }
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    private func applySettings() {
        panel.setTheme(settings.theme)
        panel.setAlignment(settings.alignment)
        panel.setSparkDisplay(lanes: settings.sparkLanes, historyMinutes: settings.sparkHistoryMinutes)
        stripPanel.setTheme(settings.theme)
        stripPanel.setTemperatureUnit(settings.unit)
        stripPanel.setSettings(settings)
        if settings.enabled(.aiUsage) {
            usagePoller.start()
            usagePoller.reloadSettings()
        } else {
            usagePoller.stop()
            panel.updateSpark(nil)
        }
        applyDockState()
        settingsWindow?.syncMenuSelections()
    }

    func installMainMenu() {
        let main = NSMenu()
        let application = NSMenuItem()
        let menu = NSMenu()
        let preferences = menu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        preferences.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Dockside", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        application.submenu = menu
        main.addItem(application)

        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(withTitle: file.title, action: nil, keyEquivalent: "").submenu = file

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = main
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openSettings(nil)
        return false
    }

    @objc func openSettings(_ sender: Any?) { showSettings(section: nil) }

    private func showSettings(section: SettingsWindowController.Section?) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(settings: settings, onChange: { [weak self] in
                self?.applySettings()
            }, loginEnabled: {
                SMAppService.mainApp.status == .enabled
            }, onLogin: { [weak self] enabled in
                self?.setOpenAtLogin(enabled) ?? false
            }, reportedLanes: { [weak self] in
                self?.panel.sparkReportedLanes
            }, sourceStatus: { [weak self] in
                self?.sourceStatus
            })
        }
        settingsWindow?.open(section: section)
    }

    @objc func selectTemperatureUnit(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String, TemperatureUnit(rawValue: rawValue) != nil else { return }
        settings.defaults.set(rawValue, forKey: TemperatureUnit.preferenceKey)
        applySettings()
    }

    @objc func selectTheme(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String, DocksideTheme(rawValue: rawValue) != nil else { return }
        settings.defaults.set(rawValue, forKey: DocksideSettings.themeKey)
        applySettings()
    }

    @objc func toggleOpenAtLogin(_ sender: NSMenuItem) {
        _ = setOpenAtLogin(SMAppService.mainApp.status != .enabled)
        settingsWindow?.syncMenuSelections()
    }

    private func setOpenAtLogin(_ enabled: Bool) -> Bool {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled { try service.register() }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            let applied = (service.status == .enabled) == enabled
            if applied { settings.defaults.set(enabled, forKey: Self.launchAtLoginKey) }
            return applied
        } catch {
            NSLog("Dockside could not update Launch at Login: %@", error.localizedDescription)
            return false
        }
    }

    private func registerLoginItemOnFirstLaunch() {
        let appPath = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        guard appPath.hasPrefix("/Applications/") else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.loginRegistrationAttemptedKey),
              defaults.object(forKey: Self.launchAtLoginKey) == nil else { return }
        if SMAppService.mainApp.status == .enabled {
            defaults.set(true, forKey: Self.loginRegistrationAttemptedKey)
            return
        }
        do {
            try SMAppService.mainApp.register()
            defaults.set(true, forKey: Self.loginRegistrationAttemptedKey)
        } catch {
            NSLog("Dockside could not register Open at Login: %@", error.localizedDescription)
        }
    }
}
