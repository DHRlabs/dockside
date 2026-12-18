import AppKit

enum DocksideTheme: String, CaseIterable {
    case material, glass, pixel, ticks

    var title: String {
        switch self {
        case .ticks: "Rounded Ticks"
        case .glass: "Glass"
        case .material: "Material"
        case .pixel: "Pixel"
        }
    }

    var usesGlass: Bool { self != .material }
}

struct DocksidePalette {
    let dark: Bool

    init(dark: Bool) { self.dark = dark }

    init(_ appearance: NSAppearance) {
        dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    var plate: NSColor { pair(0x1C1C1E, 0xFBFBFA) }
    var primary: NSColor { pair(0xF5F5F7, 0x1D1D1F) }
    var secondary: NSColor { pair(0xA1A1A6, 0x55555B) }
    var tertiary: NSColor { pair(0x6E6E73, 0x66666D) }
    var border: NSColor { hairline(dark: 0.14, light: 0.12) }
    var ghostWhite: NSColor { hairline(dark: 0.12, light: 0.10) }
    var track: NSColor { hairline(dark: 0.16, light: 0.14) }
    var buttonHighlight: NSColor { hairline(dark: 0.08, light: 0.06) }
    var tile: NSColor { hairline(dark: 0.06, light: 0.035) }
    /// The tile color flattened onto the plate, for badges that must hide what is behind them.
    var tileSolid: NSColor { Self.mix(plate, dark ? .white : .black, Double(tile.alphaComponent)) }
    var fable: NSColor { pair(0x7F74F2, 0x5B4FD6) }
    /// NVIDIA green; the light value holds 3:1 against the light plate.
    var spark: NSColor { pair(0x76B900, 0x568A00) }
    var resetText: NSColor { pair(0x8E8E93, 0x66666D) }
    /// The caution tone for a held or backed-off verdict; never red.
    var amber: NSColor { pair(0xFFB020, 0xA86400) }

    // MARK: AI providers. Weekly is the rich color; five-hour is its lighter luminous tint.

    /// The weekly (or single-window) color of a provider.
    func provider(_ provider: UsageReading.Provider) -> NSColor {
        switch provider {
        case .claude: return pair(0xE07850, 0xB04E2B)
        case .codex: return pair(0x38D1C2, 0x0E766E)
        case .gemini: return pair(0xCF52FF, 0xAA1FE0)
        case .grok: return pair(0xE8E8EA, 0x2A2A2E)
        case .deepseek: return pair(0x6F8AFF, 0x3E55D6)
        case .openrouter: return pair(0x9AA7C7, 0x56648A)
        case .feed(let hex):
            guard var base = feedColor(hex) else { return primary }
            if let (hue, saturation, brightness) = base.hsb, saturation > 0.20, Self.inRedBand(hue) {
                // Red, red-orange and magenta-red feed colors become a warm amber, clear of the red band even
                // where a chart stroke blends into the plate.
                base = NSColor(srgbRed: max(0.60, brightness), green: max(0.36, brightness * 0.64),
                               blue: max(0.20, brightness * 0.31), alpha: 1)
            }
            return dark ? base : deepened(base, contrast: 3)
        }
    }

    /// Hues a feed color may not keep: magenta-red, red and red-orange. Claude's own approved orange (hue 0.044
    /// light, 0.046 dark) is a built-in provider color, never a feed color, so this band does not touch it.
    private static let redBand: (floor: CGFloat, ceiling: CGFloat) = (0.89, 0.050)

    private static func inRedBand(_ hue: CGFloat) -> Bool { hue < redBand.ceiling || hue >= redBand.floor }

    /// The lighter luminous tint of a provider's color, for its five-hour window.
    func fiveHour(_ provider: UsageReading.Provider) -> NSColor {
        switch provider {
        case .claude: return pair(0xFFB89D, 0xEA8F6E)
        case .codex: return pair(0x8FFFF4, 0x129E92)
        case .gemini: return pair(0xE297FF, 0xC778EA)
        case .grok, .deepseek, .openrouter, .feed: return lightTint(self.provider(provider))
        }
    }

    private func lightTint(_ base: NSColor) -> NSColor {
        guard let hsb = base.hsb else { return base }
        let tinted = NSColor(hue: hsb.h, saturation: hsb.s * 0.6, brightness: 1, alpha: 1)
        return dark ? tinted : deepened(tinted, contrast: 2.2)
    }

    /// Provider colors for small percentage text.
    func usageText(_ provider: UsageReading.Provider, fiveHour: Bool) -> NSColor {
        let color = fiveHour ? self.fiveHour(provider) : self.provider(provider)
        return legible(color)
    }

    func legible(_ color: NSColor) -> NSColor {
        dark ? color : deepened(color, contrast: 4.5)
    }

    /// Steps brightness down until the color holds the given contrast ratio against the light plate.
    private func deepened(_ color: NSColor, contrast: Double) -> NSColor {
        guard var hsb = color.hsb else { return color }
        let plate = Self.luminance(Self.rgb(0xF5F5F7))
        var result = NSColor(hue: hsb.h, saturation: hsb.s, brightness: hsb.b, alpha: 1)
        while hsb.b > 0.05, (plate + 0.05) / (Self.luminance(result) + 0.05) < contrast {
            hsb.b -= 0.02
            result = NSColor(hue: hsb.h, saturation: hsb.s, brightness: hsb.b, alpha: 1)
        }
        return result
    }

    static func luminance(_ color: NSColor) -> Double {
        guard let c = color.usingColorSpace(.sRGB) else { return 0 }
        func channel(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent)
            + 0.0722 * channel(c.blueComponent)
    }

    // MARK: System cockpit

    var cpu: NSColor { pair(0x2EDBD0, 0x0E8A82) }
    var gpu: NSColor { pair(0x4BA3FF, 0x1B6AD6) }
    var ramCompressed: NSColor { Self.rgb(0xB79CFF) }
    var parkedSwap: NSColor { Self.rgb(0x7482C9) }

    /// An unlit instrument keeps its own gauge color at low alpha.
    func ghost(_ color: NSColor) -> NSColor { color.withAlphaComponent(dark ? 0.22 : 0.25) }
    /// The zone a bullet bar shades up to the even-pace mark.
    func paceZone(_ color: NSColor) -> NSColor { color.withAlphaComponent(dark ? 0.36 : 0.28) }

    func memory(_ stage: MemoryTankStage?) -> NSColor {
        switch stage {
        case .roomy, .packing: pair(0x34D67B, 0x18874B)
        case .full: pair(0xFFC53D, 0xB07400)
        case .spilling: pair(0xFF8A1F, 0xC95600)
        case .flooded: pair(0xFF453A, 0xC7231A)
        case nil: secondary
        }
    }

    private static let thermalStops: [(celsius: Double, dark: UInt32, light: UInt32)] = [
        (35, 0x3FE0C5, 0x0E9C86), (50, 0x34D67B, 0x169C54), (68, 0xFFCC33, 0xB77400),
        (82, 0xFF8A1F, 0xD2600A), (95, 0xFF453A, 0xD92D20)
    ]

    /// The thermal color at a temperature, interpolated between stops; never neutral.
    func thermal(_ celsius: Double) -> NSColor {
        let stops = Self.thermalStops.map { Self.rgb(dark ? $0.dark : $0.light) }
        let at = Self.thermalStops.map(\.celsius)
        guard let first = at.first, let last = at.last else { return primary }
        if celsius <= first { return stops[0] }
        if celsius >= last { return stops[stops.count - 1] }
        let upper = at.firstIndex { $0 >= celsius } ?? at.count - 1
        let lower = max(0, upper - 1)
        return Self.mix(stops[lower], stops[upper], (celsius - at[lower]) / (at[upper] - at[lower]))
    }

    static func mix(_ a: NSColor, _ b: NSColor, _ t: Double) -> NSColor {
        guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return a }
        let t = CGFloat(min(1, max(0, t)))
        return NSColor(srgbRed: x.redComponent + (y.redComponent - x.redComponent) * t,
                       green: x.greenComponent + (y.greenComponent - x.greenComponent) * t,
                       blue: x.blueComponent + (y.blueComponent - x.blueComponent) * t,
                       alpha: x.alphaComponent + (y.alphaComponent - x.alphaComponent) * t)
    }

    static func cornerRadius(height: CGFloat) -> CGFloat {
        max(6, min(12, (height * 0.17).rounded()))
    }

    private func pair(_ darkHex: UInt32, _ lightHex: UInt32) -> NSColor {
        Self.rgb(dark ? darkHex : lightHex)
    }

    private func hairline(dark darkAlpha: CGFloat, light lightAlpha: CGFloat) -> NSColor {
        (dark ? NSColor.white : .black).withAlphaComponent(dark ? darkAlpha : lightAlpha)
    }
}

extension NSColor {
    fileprivate var hsb: (h: CGFloat, s: CGFloat, b: CGFloat)? {
        guard let c = usingColorSpace(.sRGB) else { return nil }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return (h, s, b)
    }
}

func feedColor(_ hex: String?) -> NSColor? {
    guard let hex = hex?.trimmingCharacters(in: .whitespacesAndNewlines),
          hex.count == 7, hex.hasPrefix("#"),
          let value = UInt32(hex.dropFirst(), radix: 16),
          hex.dropFirst().allSatisfy(\.isHexDigit) else { return nil }
    return DocksidePalette.rgb(value)
}

func textSize(_ text: String, font: NSFont) -> NSSize {
    (text as NSString).size(withAttributes: [.font: font])
}

func fontHeight(_ font: NSFont) -> CGFloat {
    font.ascender - font.descender + font.leading
}

func fittedMeterFont(_ reference: String, width: CGFloat, size: CGFloat, weight: NSFont.Weight) -> NSFont {
    var font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    let measured = ceil(textSize(reference, font: font).width)
    guard measured > width else { return font }
    var fittedSize = max(5, size * width / measured)
    font = .monospacedDigitSystemFont(ofSize: fittedSize, weight: weight)
    while fittedSize > 5, ceil(textSize(reference, font: font).width) > width {
        fittedSize = max(5, fittedSize - 0.5)
        font = .monospacedDigitSystemFont(ofSize: fittedSize, weight: weight)
    }
    return font
}

private let docksideParagraphStyles: [NSTextAlignment: NSParagraphStyle] = {
    Dictionary(uniqueKeysWithValues: [NSTextAlignment.left, .center, .right].map { alignment in
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        return (alignment, style)
    })
}()

func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor,
              alignment: NSTextAlignment = .left) {
    guard rect.width > 0, rect.height > 0 else { return }
    let attributes: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: color,
        .paragraphStyle: docksideParagraphStyles[alignment] ?? docksideParagraphStyles[.left]!
    ]
    (text as NSString).draw(in: rect, withAttributes: attributes)
}

extension NSView {
    var docksidePalette: DocksidePalette { DocksidePalette(effectiveAppearance) }
}
