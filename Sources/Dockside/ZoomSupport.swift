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

/// One tile-to-zoom transition. Zooming in grows the zoomed card out of the clicked tile while the overview
/// recedes and fades; zooming out shrinks the card back into the tile while the overview returns. Both sides
/// are bitmap snapshots of the visible viewport, animated as Core Animation layers inside a clipped overlay laid
/// over that viewport, so the real view and its panel never change size or shape and a scrolled overview animates
/// in place. The overlay never takes the pointer. A new transition in the same direction, `cancel()`, a viewport
/// that changes size, or the owner going away removes it at once; a new transition in the opposite direction
/// starts from the layers' live on-screen state. A late completion from an earlier transition is ignored.
@MainActor
final class ZoomTransition {
    static let zoomInDuration: CFTimeInterval = 0.24
    static let zoomOutDuration: CFTimeInterval = 0.20
    static let backgroundDuration: CFTimeInterval = 0.20
    static let tileRadius: CGFloat = 10
    static let recede: CGFloat = 0.97
    static let zoomInCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    static let zoomOutCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.0, 0.2, 1.0)

    private struct Snapshot {
        let image: CGImage
        let size: NSSize
        let scale: CGFloat
    }

    /// Where the layers of a running transition are on screen right now.
    struct LiveState {
        var position: CGPoint
        var scaleX: CGFloat
        var scaleY: CGFloat
        var opacity: Float
        var cornerRadius: CGFloat
        var backgroundOpacity: Float
        var backgroundScale: CGFloat
    }

    /// Overlay that holds the transition layers; the pointer passes through it.
    private final class Host: NSView {
        override var isFlipped: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// Replaced in checks that cannot flip the system setting.
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private weak var view: NSView?
    private let cornerRadius: CGFloat
    private var host: Host?
    private var activeZoomingIn = true
    private var activeViewport: NSRect?
    private var observers: [NSObjectProtocol] = []
    private(set) var generation = 0
    /// Counts for checks: transitions animated, ones that ran to the end, and ones cut short.
    private(set) var startedCount = 0
    private(set) var completedCount = 0
    private(set) var cancelledCount = 0
    /// The tile rect (in the visible viewport's top-left coordinates) the last animated transition grew from or shrank into.
    private(set) var lastOrigin: NSRect?
    /// The live state the last transition started from when it interrupted an opposite one; nil when it started clean.
    private(set) var lastInterruption: LiveState?
    private(set) var foreground: CALayer?
    private(set) var background: CALayer?

    init(view: NSView, cornerRadius: CGFloat) {
        self.view = view
        self.cornerRadius = cornerRadius
    }

    /// True while the overlay is up; the owner skips drawing then so only the snapshots show.
    var isActive: Bool { host != nil }
    /// The live view stays blank on screen while the overlay animates; bitmap renders (checks, snapshots) still draw it.
    var hidesLiveDrawing: Bool { host != nil && NSGraphicsContext.current?.isDrawingToScreen != false }
    var layerCount: Int { host?.layer?.sublayers?.count ?? 0 }

    /// The part of `view` the user sees: the scroll view's visible rect inside the document, or the whole view.
    private func viewport(of view: NSView) -> NSRect {
        guard let clip = view.enclosingScrollView?.contentView else { return view.bounds }
        let visible = clip.bounds.intersection(view.bounds)
        return visible.isNull || visible.isEmpty ? view.bounds : visible
    }

    private func canAnimate(_ view: NSView) -> Bool {
        view.window?.isVisible == true && view.bounds.width > 0 && view.bounds.height > 0 && !reduceMotion()
    }

    /// Runs `change`, which flips the view between overview and zoom, with the transition around it. `origin` names
    /// the tile (in the view's own coordinates) and is read while the view shows the overview: before the change when
    /// zooming in, after it when zooming out. Without a visible window, or with Reduce Motion on, the change just happens.
    func run(zoomingIn: Bool, origin: () -> NSRect?, change: () -> Void) {
        let live = interruptedState(zoomingIn: zoomingIn)
        cancel()
        lastInterruption = live
        guard let view, canAnimate(view) else {
            change()
            return
        }
        let beforePort = viewport(of: view)
        let tile = zoomingIn ? origin() : nil
        let before = snapshot(view, in: beforePort)
        change()
        let afterPort = viewport(of: view)
        guard canAnimate(view), afterPort.size == beforePort.size, let before, let after = snapshot(view, in: afterPort) else { return }
        // The clicked tile is in document coordinates; the layers live in the viewport, so it moves to viewport
        // coordinates and is clamped to what is actually visible.
        let port = zoomingIn ? beforePort : afterPort
        let sized = NSRect(origin: .zero, size: port.size)
        let visibleTile = (zoomingIn ? tile : origin()).map { $0.offsetBy(dx: -port.minX, dy: -port.minY).intersection(sized) }
        let rect = visibleTile.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
            ?? sized.insetBy(dx: sized.width * 0.1, dy: sized.height * 0.1)
        begin(view, viewport: afterPort, zoomingIn: zoomingIn, origin: rect, before: before, after: after, live: live)
    }

    /// Removes the overlay at once and lets the view draw itself again.
    func cancel() {
        generation += 1
        guard host != nil else { return }
        cancelledCount += 1
        teardown()
    }

    private func finish(_ token: Int) {
        guard token == generation, host != nil else { return }
        completedCount += 1
        teardown()
    }

    private func teardown() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        host?.removeFromSuperview()
        host = nil
        foreground = nil
        background = nil
        activeViewport = nil
        view?.needsDisplay = true
    }

    /// The visible viewport changed size or scroll origin under a running transition, so its snapshots no longer align.
    private func viewportChanged() {
        guard let view, host != nil, let activeViewport, viewport(of: view) != activeViewport else { return }
        cancel()
    }

    /// The layers' on-screen state, read from their presentation layers, when the transition running now goes the
    /// other way and still fits the viewport; otherwise nil and the new transition starts clean.
    private func interruptedState(zoomingIn: Bool) -> LiveState? {
        guard let view, host != nil, activeZoomingIn != zoomingIn, activeViewport == viewport(of: view),
              let card = foreground?.presentation(), let back = background?.presentation() else { return nil }
        func scale(_ layer: CALayer, _ axis: String) -> CGFloat {
            CGFloat((layer.value(forKeyPath: "transform.scale.\(axis)") as? NSNumber)?.doubleValue ?? 1)
        }
        return LiveState(position: card.position, scaleX: scale(card, "x"), scaleY: scale(card, "y"), opacity: card.opacity,
                         cornerRadius: card.cornerRadius, backgroundOpacity: back.opacity, backgroundScale: scale(back, "x"))
    }

    /// A bitmap of `rect`, drawn the way the view itself draws on screen: under its own effective appearance, so
    /// dynamic colors resolve to the same light or dark values as the live view.
    private func snapshot(_ view: NSView, in rect: NSRect) -> Snapshot? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        if let data = rep.bitmapData { memset(data, 0, rep.bytesPerRow * rep.pixelsHigh) }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: rect, to: rep) }
        guard let image = rep.cgImage else { return nil }
        return Snapshot(image: image, size: rect.size, scale: CGFloat(rep.pixelsWide) / max(1, rect.width))
    }

    private func begin(_ view: NSView, viewport: NSRect, zoomingIn: Bool, origin: NSRect, before: Snapshot, after: Snapshot,
                       live: LiveState?) {
        let size = viewport.size
        let overlay = Host(frame: viewport)
        overlay.wantsLayer = true
        overlay.layer?.masksToBounds = true
        overlay.layer?.cornerRadius = cornerRadius
        host = overlay
        activeZoomingIn = zoomingIn
        activeViewport = viewport
        view.addSubview(overlay)
        view.needsDisplay = true
        var watched = [view]
        if let clip = view.enclosingScrollView?.contentView { watched.append(clip) }
        for item in watched {
            item.postsFrameChangedNotifications = true
            item.postsBoundsChangedNotifications = true
            for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.viewportChanged() }
                })
            }
        }

        // Layers use the usual bottom-left origin, so the viewport's top-left rects are flipped once, here.
        func layer(_ snapshot: Snapshot) -> CALayer {
            let layer = CALayer()
            layer.contents = snapshot.image
            layer.contentsScale = snapshot.scale
            layer.masksToBounds = true
            layer.bounds = CGRect(origin: .zero, size: snapshot.size)
            layer.position = CGPoint(x: snapshot.size.width / 2, y: size.height - snapshot.size.height / 2)
            return layer
        }
        let outgoing = layer(before), incoming = layer(after)
        let back = zoomingIn ? outgoing : incoming
        let card = zoomingIn ? incoming : outgoing
        let cardSize = zoomingIn ? after.size : before.size
        let home = card.position
        let tileCenter = CGPoint(x: origin.midX, y: size.height - origin.midY)
        let scaleX = max(0.001, origin.width / max(1, cardSize.width))
        let scaleY = max(0.001, origin.height / max(1, cardSize.height))
        overlay.layer?.addSublayer(back)
        overlay.layer?.addSublayer(card)
        lastOrigin = origin
        foreground = card
        background = back
        startedCount += 1
        generation += 1
        let token = generation

        func animate(_ target: CALayer, _ keyPath: String, from: Any, to: Any, duration: CFTimeInterval,
                     curve: CAMediaTimingFunction) {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.timingFunction = curve
            target.add(animation, forKey: keyPath)
        }
        let ease = CAMediaTimingFunction(name: .easeOut)
        // An interrupted transition continues from where its layers are on screen instead of snapping to an end.
        let cardPosition = live?.position ?? (zoomingIn ? tileCenter : home)
        let cardScaleX = live?.scaleX ?? (zoomingIn ? scaleX : 1)
        let cardScaleY = live?.scaleY ?? (zoomingIn ? scaleY : 1)
        let cardOpacity = live?.opacity ?? (zoomingIn ? 0.35 : 1)
        let cardRadius = live?.cornerRadius ?? (zoomingIn ? Self.tileRadius : 0)
        let backOpacity = live?.backgroundOpacity ?? (zoomingIn ? 1 : 0)
        let backScale = live?.backgroundScale ?? (zoomingIn ? 1 : Self.recede)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if zoomingIn {
            back.opacity = 0
            back.setAffineTransform(CGAffineTransform(scaleX: Self.recede, y: Self.recede))
            card.cornerRadius = 0
            animate(back, "opacity", from: backOpacity, to: 0, duration: Self.backgroundDuration, curve: ease)
            animate(back, "transform.scale", from: backScale, to: Self.recede, duration: Self.backgroundDuration, curve: ease)
            animate(card, "position", from: NSValue(point: cardPosition), to: NSValue(point: home),
                    duration: Self.zoomInDuration, curve: Self.zoomInCurve)
            animate(card, "transform.scale.x", from: cardScaleX, to: 1, duration: Self.zoomInDuration, curve: Self.zoomInCurve)
            animate(card, "transform.scale.y", from: cardScaleY, to: 1, duration: Self.zoomInDuration, curve: Self.zoomInCurve)
            animate(card, "cornerRadius", from: cardRadius, to: 0, duration: Self.zoomInDuration, curve: Self.zoomInCurve)
            animate(card, "opacity", from: cardOpacity, to: 1, duration: Self.zoomInDuration, curve: Self.zoomInCurve)
        } else {
            back.opacity = 1
            card.opacity = 0
            card.cornerRadius = Self.tileRadius
            card.position = tileCenter
            card.setAffineTransform(CGAffineTransform(scaleX: scaleX, y: scaleY))
            animate(back, "opacity", from: backOpacity, to: 1, duration: Self.zoomOutDuration, curve: ease)
            animate(back, "transform.scale", from: backScale, to: 1, duration: Self.zoomOutDuration, curve: ease)
            animate(card, "position", from: NSValue(point: cardPosition), to: NSValue(point: tileCenter),
                    duration: Self.zoomOutDuration, curve: Self.zoomOutCurve)
            animate(card, "transform.scale.x", from: cardScaleX, to: scaleX, duration: Self.zoomOutDuration, curve: Self.zoomOutCurve)
            animate(card, "transform.scale.y", from: cardScaleY, to: scaleY, duration: Self.zoomOutDuration, curve: Self.zoomOutCurve)
            animate(card, "cornerRadius", from: cardRadius, to: Self.tileRadius, duration: Self.zoomOutDuration, curve: Self.zoomOutCurve)
            animate(card, "opacity", from: cardOpacity, to: 0, duration: Self.zoomOutDuration, curve: Self.zoomOutCurve)
        }
        CATransaction.commit()
        let total = zoomingIn ? Self.zoomInDuration : Self.zoomOutDuration
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.03) { [weak self] in
            MainActor.assumeIsolated { self?.finish(token) }
        }
    }
}
