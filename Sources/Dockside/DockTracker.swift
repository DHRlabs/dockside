import AppKit
import ApplicationServices
import CoreGraphics

@MainActor
final class DockTracker {
    private let onState: (DockState) -> Void
    private var timer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var promptedForAccessibility = false
    private var dockPID: pid_t?
    private var dockList: AXUIElement?
    private var lastState: DockState?
    private var lastAXError: AXError?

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

        if dockPID != dock.processIdentifier {
            dockPID = dock.processIdentifier
            dockList = nil
        }
        lastAXError = nil
        if dockList == nil {
            let application = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(application, 0.1)
            let children: [AXUIElement]? = attribute(application, kAXChildrenAttribute)
            dockList = children?.first { child in
                AXUIElementSetMessagingTimeout(child, 0.1)
                let role: String? = attribute(child, kAXRoleAttribute)
                return role == (kAXListRole as String)
            }
        }
        guard let list = dockList else {
            emit(lastAXError == nil || lastAXError == .noValue ? .hidden : .indeterminate)
            return
        }
        lastAXError = nil
        guard let position: AXValue = attribute(list, kAXPositionAttribute),
              let size: AXValue = attribute(list, kAXSizeAttribute),
              let orientation: String = attribute(list, kAXOrientationAttribute) else {
            dockList = nil
            emit(lastAXError == .noValue ? .hidden : .indeterminate)
            return
        }

        var axOrigin = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &axOrigin),
              AXValueGetValue(size, .cgSize, &axSize),
              axOrigin.x.isFinite, axOrigin.y.isFinite,
              axSize.width.isFinite, axSize.height.isFinite,
              orientation == (kAXHorizontalOrientationValue as String) ||
                orientation == (kAXVerticalOrientationValue as String),
              let primaryScreenHeight = NSScreen.screens.first?.frame.height
        else {
            dockList = nil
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

    func snapped(_ rect: CGRect) -> CGRect {
        func pixel(_ coordinate: CGFloat) -> CGFloat {
            (coordinate * backingScale).rounded() / backingScale
        }
        let x = pixel(rect.minX)
        let y = pixel(rect.minY)
        return CGRect(x: x, y: y, width: pixel(rect.maxX) - x, height: pixel(rect.maxY) - y)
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
