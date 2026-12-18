import AppKit

/// Holds the overlay card and reports the pointer entering and leaving the whole panel, so clicking a tile
/// (which resizes the panel under a stationary pointer) never reads as the pointer leaving.
@MainActor
private final class StatsHoverContainer: NSView {
    var onHover: ((Bool) -> Void)?

    private let card: NSView

    init(card: NSView) {
        self.card = card
        super.init(frame: .zero)
        addSubview(card)
    }

    /// The card always fills the panel exactly; it sets its own size when it zooms, so it never autoresizes.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        card.frame = bounds
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

@MainActor
final class StatsHoverPanel: NSPanel {
    let card = StatsOverlayView()
    private let container: StatsHoverContainer
    private let backdrop: GlassBackdropView
    private let escape = EscapeKeyMonitor()
    /// The pointer entered or left the panel.
    var onHover: ((Bool) -> Void)? {
        get { container.onHover }
        set { container.onHover = newValue }
    }
    /// Called after the card zooms in or out; the owner places the panel for the new size.
    var onZoomChange: (() -> Void)?

    init() {
        container = StatsHoverContainer(card: card)
        backdrop = GlassBackdropView(contentView: container, cornerRadius: 12)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = backdrop
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        card.onZoomChange = { [weak self] in self?.cardZoomChanged() }
    }

    private func cardZoomChanged() {
        updateEscape()
        onZoomChange?()
    }

    /// Esc leaves the zoom, watched only while the panel is on screen and zoomed.
    private func updateEscape() {
        let wanted = isVisible && card.zoom != nil
        if wanted, !escape.isRunning {
            escape.start { [weak self] in self?.card.exitZoom() }
        } else if !wanted, escape.isRunning {
            escape.stop()
        }
    }

    var isWatchingEscape: Bool { escape.isRunning }
    var escapeInstallCount: Int { escape.installCount }

    /// Hiding always leaves the zoom, so the next hover opens on the overview.
    override func orderOut(_ sender: Any?) {
        card.resetZoom()
        escape.stop()
        super.orderOut(sender)
    }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        backdrop.setTheme(theme)
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    func show(tiles: [StatsOverlayView.Tile], apps: [(String, String)], detail: StatsOverlayView.Detail, now: Date,
              at point: CGPoint, location: DockLocation) {
        card.update(tiles: tiles, apps: apps, detail: detail, now: now)
        place(at: point, location: location)
        if !isVisible { orderFrontRegardless() }
        updateEscape()
    }

    /// Anchors the panel's bottom edge above the strip at `point`, clamped inside the screen.
    func place(at point: CGPoint, location: DockLocation) {
        let size = card.preferredSize
        let frame = location.hoverFrame(size: size, x: point.x - size.width / 2, above: point.y)
        if self.frame != frame { setFrame(frame, display: true) }
    }
}

@MainActor
final class StatsOverlayView: NSView {
    struct Tile {
        let metric: SystemStatsView.Metric
        let title: String
        let live: String
        /// The big value in the zoomed header; differs from `live` for memory, which zooms to gigabytes.
        let zoomLive: String
        /// The newest reading as a number (percent, or degrees Celsius), or nil when it is unavailable right now.
        let liveValue: Double?
        let peak: String
        let detail: String?
        let samples: [MinuteSamples<Double?>.Sample]
        let range: ClosedRange<Double>
        /// The tile's accent in the palette the overlay draws with, so it always follows the overlay's own appearance.
        let color: (DocksidePalette) -> NSColor
        /// One chart value as text: the tooltip and the summary strip.
        let format: (Double) -> String
        /// A chart value as a short axis label.
        let axis: (Double) -> String
    }

    /// One app in a ranked list: its name, the value that sets its bar, and that value as text.
    struct AppRow {
        let name: String
        let value: Double
        let text: String
    }

    /// The memory split that backs the zoomed RAM view, in bytes.
    struct MemorySplit {
        let stage: String
        let physical: UInt64
        let appWired: UInt64
        let compressed: UInt64
        let free: UInt64
        let swap: UInt64?
        let swapState: String?
    }

    /// What the zoomed views show beside their charts, from the system readings Dockside already takes.
    struct Detail {
        var cpuApps: [AppRow] = []
        var gpuApps: [AppRow] = []
        var ramApps: [AppRow] = []
        var memory: MemorySplit?
        var thermalCelsius: Double?
    }

    private(set) var tiles: [Tile] = []
    private var apps: [(String, String)] = []
    var detail = Detail()
    private(set) var now = Date()
    /// The metric the card is zoomed into; nil shows the overview.
    var zoom: SystemStatsView.Metric?
    var onZoomChange: (() -> Void)?
    var hoverMetric: SystemStatsView.Metric?
    var hoverBack = false
    var scrub: NSPoint?
    /// The overlay's size when the zoom opened; the zoomed card keeps exactly this size, so the panel never moves.
    var zoomCanvas: NSSize?
    private(set) lazy var transition = ZoomTransition(view: self, cornerRadius: 12)
    let tileHeight: CGFloat = 101
    let gap: CGFloat = 8
    let pad: CGFloat = 12
    override var isFlipped: Bool { true }

    /// One size for the overview and every zoom, so the panel stays put when a tile opens. The overview is never
    /// shorter than the zoom needs, and a zoom keeps the size its overview had.
    var preferredSize: NSSize {
        if zoom != nil, let zoomCanvas { return zoomCanvas }
        let rows = CGFloat((tiles.count + 1) / 2)
        let appsHeight = apps.isEmpty ? 0 : CGFloat(23 + apps.count * 19)
        return NSSize(width: Self.panelWidth, height: max(Self.zoomMinHeight, 39 + rows * (tileHeight + gap) + appsHeight + pad))
    }

    /// Where each overview tile sits.
    func tileRect(at index: Int) -> NSRect {
        let width = bounds.width - 2 * pad
        let tileWidth = tiles.count == 1 ? width : (width - gap) / 2
        return NSRect(x: pad + CGFloat(index % 2) * (tileWidth + gap), y: 38 + CGFloat(index / 2) * (tileHeight + gap),
                      width: tileWidth, height: tileHeight)
    }

    func update(tiles: [Tile], apps: [(String, String)], detail: Detail, now: Date) {
        self.tiles = tiles
        self.apps = apps
        self.detail = detail
        self.now = now
        if let zoom, !tiles.contains(where: { $0.metric == zoom }) {
            transition.cancel()
            self.zoom = nil
            zoomCanvas = nil
            hoverMetric = nil
            hoverBack = false
            scrub = nil
            onZoomChange?()
        }
        setAccessibilityElement(true)
        setAccessibilityLabel("System Stats")
        let readings = tiles.map { "\($0.title) \($0.live), 60-second peak \($0.peak)" + ($0.detail.map { ", \($0)" } ?? "") }
        setAccessibilityValue((readings + apps.map { "\($0.0) \($0.1)" }).joined(separator: ". "))
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: Pointer

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { pointerMoved(to: nil) }
    override func cursorUpdate(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseDown(with event: NSEvent) { click(at: convert(event.locationInWindow, from: nil)) }

    override func draw(_ dirtyRect: NSRect) {
        guard !transition.hidesLiveDrawing else { return }
        let palette = docksidePalette
        if let zoom {
            drawZoom(zoom, palette: palette)
            return
        }
        let width = bounds.width - 2 * pad
        let headerFont = NSFont.systemFont(ofSize: 15, weight: .bold)
        let labelFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let textFont = NSFont.systemFont(ofSize: 11)
        drawText("System Stats", in: NSRect(x: pad, y: 10, width: width, height: 20),
                 font: headerFont, color: palette.primary)
        drawText("Last 60 seconds", in: NSRect(x: pad, y: 12, width: width, height: 16),
                 font: textFont, color: palette.secondary, alignment: .right)
        let tileWidth = tiles.count == 1 ? width : (width - gap) / 2
        for (index, tile) in tiles.enumerated() {
            let rect = NSRect(x: pad + CGFloat(index % 2) * (tileWidth + gap),
                              y: 38 + CGFloat(index / 2) * (tileHeight + gap),
                              width: tileWidth, height: tileHeight)
            drawOverlayTile(rect, palette: palette)
            if hoverMetric == tile.metric {
                palette.buttonHighlight.setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).fill()
                palette.secondary.withAlphaComponent(0.55).setStroke()
                let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
                ring.lineWidth = 1
                ring.stroke()
            }
            let x = rect.minX + 9
            let y = rect.minY + 7
            let content = rect.width - 18
            drawText(tile.title, in: NSRect(x: x, y: y + 2, width: content * 0.54, height: 17),
                     font: labelFont, color: palette.secondary)
            drawText(tile.live, in: NSRect(x: x + content * 0.54, y: y, width: content * 0.46, height: 22),
                     font: .monospacedDigitSystemFont(ofSize: 16, weight: .bold),
                     color: palette.primary, alignment: .right)
            drawMinuteChart(tile.samples, now: now, range: tile.range,
                            in: NSRect(x: x, y: y + 27, width: content, height: 31),
                            color: tile.color(palette), palette: palette, flipped: true)
            drawText("Peak \(tile.peak)", in: NSRect(x: x, y: y + 62, width: content, height: 14),
                     font: textFont, color: palette.secondary)
            if let detail = tile.detail {
                drawText(detail, in: NSRect(x: x, y: y + 76, width: content, height: 14),
                         font: textFont, color: palette.secondary)
            }
        }
        guard !apps.isEmpty else { return }
        var top = 38 + CGFloat((tiles.count + 1) / 2) * (tileHeight + gap)
        drawText("Top Apps", in: NSRect(x: pad, y: top, width: width, height: 18),
                 font: .systemFont(ofSize: 12, weight: .bold), color: palette.primary)
        top += 20
        for (label, app) in apps {
            palette.border.setFill()
            NSRect(x: pad, y: top, width: width, height: 0.5).fill()
            drawText(label, in: NSRect(x: pad, y: top + 2, width: 72, height: 16),
                     font: labelFont, color: palette.secondary)
            drawText(app, in: NSRect(x: pad + 74, y: top + 2, width: width - 74, height: 16),
                     font: textFont, color: palette.primary, alignment: .right)
            top += 19
        }
    }
}
