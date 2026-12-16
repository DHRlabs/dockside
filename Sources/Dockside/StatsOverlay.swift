import AppKit

@MainActor
final class StatsHoverPanel: NSPanel {
    let card = StatsOverlayView()
    private let backdrop: GlassBackdropView

    init() {
        backdrop = GlassBackdropView(contentView: card, cornerRadius: 12)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = backdrop
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    func setTheme(_ theme: DocksideTheme) {
        hasShadow = theme == .material
        backdrop.setTheme(theme)
    }

    func refreshGlassAppearance() { backdrop.refreshAppearance() }

    func show(tiles: [StatsOverlayView.Tile], apps: [(String, String)], now: Date, at point: CGPoint,
              location: DockLocation) {
        card.update(tiles: tiles, apps: apps, now: now)
        let size = card.preferredSize
        let frame = location.hoverFrame(size: size, x: point.x - size.width / 2, above: point.y)
        if self.frame != frame { setFrame(frame, display: true) }
        if !isVisible { orderFrontRegardless() }
    }
}

@MainActor
final class StatsOverlayView: NSView {
    struct Tile {
        let title: String
        let live: String
        let peak: String
        let detail: String?
        let samples: [MinuteSamples<Double?>.Sample]
        let range: ClosedRange<Double>
        let color: NSColor
    }

    private var tiles: [Tile] = []
    private var apps: [(String, String)] = []
    private var now = Date()
    private let tileHeight: CGFloat = 101
    private let gap: CGFloat = 8
    private let pad: CGFloat = 12
    override var isFlipped: Bool { true }

    var preferredSize: NSSize {
        let rows = CGFloat((tiles.count + 1) / 2)
        let appsHeight = apps.isEmpty ? 0 : CGFloat(23 + apps.count * 19)
        return NSSize(width: 372, height: 39 + rows * (tileHeight + gap) + appsHeight + pad)
    }

    func update(tiles: [Tile], apps: [(String, String)], now: Date) {
        self.tiles = tiles
        self.apps = apps
        self.now = now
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

    override func draw(_ dirtyRect: NSRect) {
        let palette = docksidePalette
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
                            color: tile.color, palette: palette, flipped: true)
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
