import AppKit

/// A whole number from a measured value that can never trap: NaN is 0 and anything past `limit` clamps to it.
func safeInt(_ value: Double, limit: Double = 1e9) -> Int {
    guard value.isFinite else { return 0 }
    return Int(min(limit, max(-limit, value)))
}

/// Watches the Esc key while an overlay is zoomed. The overlay panels never take focus, so the key is read from
/// a local monitor (events this app receives) and a global one (events for other apps); both are removed the
/// moment the zoom ends, the overlay hides, or the owner goes away.
@MainActor
final class EscapeKeyMonitor {
    static let escapeKeyCode: UInt16 = 53
    private var local: Any?
    private var global: Any?

    var isRunning: Bool { local != nil || global != nil }
    /// How many times the monitors were installed, so a check can prove a refresh does not reinstall them.
    private(set) var installCount = 0

    func start(_ onEscape: @escaping @MainActor () -> Void) {
        stop()
        installCount += 1
        local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == Self.escapeKeyCode else { return event }
            MainActor.assumeIsolated { onEscape() }
            return nil
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == Self.escapeKeyCode else { return }
            MainActor.assumeIsolated { onEscape() }
        }
    }

    func stop() {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil
        global = nil
    }

    deinit {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
    }
}
