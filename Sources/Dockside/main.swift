import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: BubblePanel!
    private var stripPanel: DockStripPanel!
    private var buttonHost: DockButtonHost!
    private var dockTracker: DockTracker!
    private var usagePoller: UsagePoller!
    private var sparkPoller: SparkPoller!
    private var systemStatsPoller: SystemStatsPoller!
    private(set) var selectedTheme: DocksideTheme = .material
    private(set) var selectedTemperatureUnit: TemperatureUnit = .system
    private var localeObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screensAsleep = false
    private var dockState: DockState = .unavailable

    private static let loginRegistrationAttemptedKey = "DocksideLoginRegistrationAttempted"
    private static let themePreferenceKey = "DocksideTheme"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        registerLoginItemOnFirstLaunch()
        selectedTheme = DocksideTheme(rawValue: UserDefaults.standard.string(forKey: Self.themePreferenceKey) ?? "") ?? .material
        selectedTemperatureUnit = TemperatureUnit(rawValue: UserDefaults.standard.string(forKey: TemperatureUnit.preferenceKey) ?? "") ?? .system
        panel = BubblePanel()
        stripPanel = DockStripPanel()
        panel.setTheme(selectedTheme)
        stripPanel.setTheme(selectedTheme)
        stripPanel.setTemperatureUnit(selectedTemperatureUnit)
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
        usagePoller = UsagePoller { [weak self] readings in
            self?.panel.update(readings)
        }
        sparkPoller = SparkPoller { [weak self] status in
            self?.panel.updateSpark(status)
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
        usagePoller.start()
        sparkPoller.start()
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
            panel.place(leftOf: location)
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
        dockTracker?.stop()
        panel?.stop()
        buttonHost?.stop()
        systemStatsPoller?.stop()
        usagePoller?.stop()
        sparkPoller?.stop()
        if let localeObserver { NotificationCenter.default.removeObserver(localeObserver) }
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    @objc func selectTemperatureUnit(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let unit = TemperatureUnit(rawValue: rawValue) else { return }
        selectedTemperatureUnit = unit
        UserDefaults.standard.set(unit.rawValue, forKey: TemperatureUnit.preferenceKey)
        stripPanel.setTemperatureUnit(unit)
    }

    @objc func selectTheme(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let theme = DocksideTheme(rawValue: rawValue) else { return }
        selectedTheme = theme
        UserDefaults.standard.set(theme.rawValue, forKey: Self.themePreferenceKey)
        panel.setTheme(theme)
        stripPanel.setTheme(theme)
    }

    @objc func toggleOpenAtLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Dockside could not update Open at Login: %@", error.localizedDescription)
        }
    }

    private func registerLoginItemOnFirstLaunch() {
        let appPath = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        guard appPath.hasPrefix("/Applications/") else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.loginRegistrationAttemptedKey) else { return }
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

let app = NSApplication.shared
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
