import AppKit
import ApplicationServices
import CoreGraphics

/// Reads the Dock's accessibility geometry. Every AX call can block on the Dock process, so all of them
/// run on one serial background queue; its state is touched only there.
private final class DockAXReader: @unchecked Sendable {
    enum Reading: Sendable {
        case hidden
        case indeterminate
        case geometry(origin: CGPoint, size: CGSize, orientation: String)
    }

    private let queue = DispatchQueue(label: "Dockside.dock-ax", qos: .userInitiated)
    private var dockPID: pid_t?
    private var dockList: AXUIElement?
    private var lastAXError: AXError?

    func read(pid: pid_t, completion: @escaping @Sendable (Reading) -> Void) {
        queue.async { completion(self.read(pid: pid)) }
    }

    private func read(pid: pid_t) -> Reading {
        if dockPID != pid {
            dockPID = pid
            dockList = nil
        }
        lastAXError = nil
        if dockList == nil {
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.1)
            let children: [AXUIElement]? = attribute(application, kAXChildrenAttribute)
            dockList = children?.first { child in
                AXUIElementSetMessagingTimeout(child, 0.1)
                let role: String? = attribute(child, kAXRoleAttribute)
                return role == (kAXListRole as String)
            }
        }
        guard let list = dockList else {
            return lastAXError == nil || lastAXError == .noValue ? .hidden : .indeterminate
        }
        // One call for all three attributes; it stops at the first one the Dock cannot answer.
        let names = [kAXPositionAttribute, kAXSizeAttribute, kAXOrientationAttribute] as CFArray
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(list, names, .stopOnError, &values)
        guard status == .success, let array = values as? [AnyObject], array.count == 3,
              CFGetTypeID(array[0]) == AXValueGetTypeID(), CFGetTypeID(array[1]) == AXValueGetTypeID(),
              let orientation = array[2] as? String else {
            dockList = nil
            return status == .noValue ? .hidden : .indeterminate
        }
        let position = array[0] as! AXValue, size = array[1] as! AXValue
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else {
            dockList = nil
            return .indeterminate
        }
        return .geometry(origin: origin, size: extent, orientation: orientation)
    }

    private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard error == .success, let typed = value as? T else {
            lastAXError = error == .success ? .failure : error
            return nil
        }
        return typed
    }
}

@MainActor
final class DockTracker {
    private let onState: (DockState) -> Void
    private let reader = DockAXReader()
    private var timer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var promptedForAccessibility = false
    private var lastState: DockState?
    private var readInFlight = false
    private var generation = 0

    init(onState: @escaping (DockState) -> Void) {
        self.onState = onState
    }

    func start() {
        guard timer == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        // ponytail: 500 ms visibility latency ceiling; use Dock AX notifications if tighter tracking is needed.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        lastState = nil
        generation += 1
    }

    private func poll() {
        guard AXIsProcessTrusted() else {
            emit(.unavailable)
            if !promptedForAccessibility {
                promptedForAccessibility = true
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            return
        }

        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
            .first(where: { !$0.isTerminated }) else {
            emit(.unavailable)
            return
        }

        // One read at a time; the next timer tick picks up whatever changed meanwhile.
        guard !readInFlight else { return }
        readInFlight = true
        let started = generation
        reader.read(pid: dock.processIdentifier) { [weak self] reading in
            Task { @MainActor in
                guard let self else { return }
                self.readInFlight = false
                guard self.generation == started else { return }
                self.publish(reading)
            }
        }
    }

    private func publish(_ reading: DockAXReader.Reading) {
        let axOrigin: CGPoint, axSize: CGSize, orientation: String
        switch reading {
        case .hidden:
            emit(.hidden)
            return
        case .indeterminate:
            emit(.indeterminate)
            return
        case .geometry(let origin, let size, let value):
            (axOrigin, axSize, orientation) = (origin, size, value)
        }
        guard axOrigin.x.isFinite, axOrigin.y.isFinite,
              axSize.width.isFinite, axSize.height.isFinite,
              orientation == (kAXHorizontalOrientationValue as String) ||
                orientation == (kAXVerticalOrientationValue as String),
              let primaryScreenHeight = NSScreen.screens.first?.frame.height
        else {
            emit(.indeterminate)
            return
        }
        guard axSize.width > 0, axSize.height > 0 else {
            emit(.hidden)
            return
        }

        let frame = CGRect(
            x: axOrigin.x,
            y: primaryScreenHeight - axOrigin.y - axSize.height,
            width: axSize.width,
            height: axSize.height
        )
        let visibleScreens = NSScreen.screens.compactMap { screen -> (NSScreen, CGRect)? in
            let overlap = frame.intersection(screen.frame)
            return overlap.isNull || overlap.width <= 0 || overlap.height <= 0 ? nil : (screen, overlap)
        }
        guard let (screen, overlap) = visibleScreens.max(by: {
            $0.1.width * $0.1.height < $1.1.width * $1.1.height
        }) else {
            emit(.hidden)
            return
        }

        let dockOrientation: DockOrientation
        if orientation == (kAXHorizontalOrientationValue as String) {
            dockOrientation = .bottom
            guard overlap.height / frame.height >= 0.9, frame.midY <= screen.frame.midY else {
                emit(.hidden)
                return
            }
        } else {
            let leftDistance = abs(frame.minX - screen.frame.minX)
            let rightDistance = abs(screen.frame.maxX - frame.maxX)
            dockOrientation = leftDistance <= rightDistance ? .left : .right
            guard overlap.width / frame.width >= 0.9,
                  min(leftDistance, rightDistance) <= 80
            else {
                emit(.hidden)
                return
            }
        }
        emit(.visible(DockLocation(frame: frame, orientation: dockOrientation, screenFrame: screen.frame,
                                   backingScale: screen.backingScaleFactor)))
    }

    private func emit(_ state: DockState) {
        guard lastState != state else { return }
        lastState = state
        onState(state)
    }
}

enum DockOrientation: Equatable {
    case bottom
    case left
    case right
}

enum DockState: Equatable {
    case visible(DockLocation)
    case hidden
    case unavailable
    case indeterminate
}

struct DockLocation: Equatable {
    let frame: CGRect
    let orientation: DockOrientation
    let screenFrame: CGRect
    var backingScale: CGFloat = 1

    var plateY: CGFloat { max(screenFrame.minY, frame.minY - 5) }

    func snapped(_ coordinate: CGFloat) -> CGFloat {
        (coordinate * backingScale).rounded() / backingScale
    }

    func snapped(_ rect: CGRect) -> CGRect {
        let x = snapped(rect.minX)
        let y = snapped(rect.minY)
        return CGRect(x: x, y: y, width: snapped(rect.maxX) - x, height: snapped(rect.maxY) - y)
    }

    /// The height between the hover card's bottom edge above `y` and the screen top, less the menu bar.
    func hoverMaxHeight(above y: CGFloat) -> CGFloat {
        max(0, screenFrame.maxY - 40 - (y + 8))
    }

    func hoverFrame(size: CGSize, x: CGFloat, above y: CGFloat) -> CGRect {
        let width = min(size.width, screenFrame.width)
        let height = min(size.height, screenFrame.height)
        return snapped(CGRect(x: min(max(x, screenFrame.minX), screenFrame.maxX - width),
                              y: min(max(y + 8, screenFrame.minY), screenFrame.maxY - height),
                              width: width, height: height))
    }
}

enum DockStage: Int {
    case hidden, micro, pinchedStatsOnly, pinched, pinchedPlus, compact, normal

    var hoverDelay: TimeInterval { rawValue >= Self.compact.rawValue ? 0.3 : 0.12 }

    static func fitting(_ available: CGFloat, previous: Self?,
                        requirements: [(Self, CGFloat)]) -> Self {
        requirements.first { stage, width in
            let upgrading = previous.map { stage.rawValue > $0.rawValue } ?? false
            return available >= width + (upgrading ? 6 : 0)
        }?.0 ?? .hidden
    }
}
