import AppKit

enum DocksideTheme: String, CaseIterable {
    case material, glass, pixel, ticks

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
    var secondary: NSColor { pair(0xA1A1A6, 0x6E6E73) }
    var tertiary: NSColor { pair(0x6E6E73, 0xA1A1A6) }
    var border: NSColor { hairline(dark: 0.14, light: 0.12) }
    var track: NSColor { hairline(dark: 0.16, light: 0.14) }
    var buttonHighlight: NSColor { hairline(dark: 0.08, light: 0.06) }
    var fable: NSColor { pair(0x7F74F2, 0x5B4FD6) }
    var resetText: NSColor { pair(0x8E8E93, 0x6E6E73) }

    // MARK: AI providers. Weekly is the rich color; five-hour is its lighter luminous tint.

    /// The weekly (or single-window) color of a provider.
    func provider(_ provider: UsageReading.Provider) -> NSColor {
        switch provider {
        case .claude: return pair(0xE07850, 0xB04E2B)
        case .codex: return pair(0x38D1C2, 0x0E766E)
        case .gemini: return pair(0xCF52FF, 0xAA1FE0)
        case .feed(let hex):
            guard let base = feedColor(hex) else { return primary }
            return dark ? base : deepened(base, contrast: 3)
        }
    }

    /// The lighter luminous tint of a provider's color, for its five-hour window.
    func fiveHour(_ provider: UsageReading.Provider) -> NSColor {
        switch provider {
        case .claude: return pair(0xFFB89D, 0xE2683A)
        case .codex: return pair(0x8FFFF4, 0x129E92)
        case .gemini: return pair(0xE297FF, 0xC453F5)
        case .feed(let hex):
            let base = feedColor(hex) ?? self.provider(provider)
            guard let hsb = base.hsb else { return base }
            let tinted = NSColor(hue: hsb.h, saturation: hsb.s * 0.6, brightness: 1, alpha: 1)
            return dark ? tinted : deepened(tinted, contrast: 2.2)
        }
    }

    /// Provider colors for small percentage text.
    func usageText(_ provider: UsageReading.Provider, fiveHour: Bool) -> NSColor {
        let color = fiveHour ? self.fiveHour(provider) : self.provider(provider)
        return dark ? color : deepened(color, contrast: 4.5)
    }

    /// Steps brightness down until the color holds the given contrast ratio against the light plate.
    private func deepened(_ color: NSColor, contrast: Double) -> NSColor {
        guard var hsb = color.hsb else { return color }
        let plate = Self.luminance(Self.rgb(0xFBFBFA))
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
    var ramPhysical: NSColor { pair(0xF28C52, 0xC25A1E) }
    var ramCompressed: NSColor { pair(0xB79CFF, 0x6D4FE0) }

    /// An unlit tick keeps its own gauge color at low alpha, like a real LED.
    func ghost(_ color: NSColor) -> NSColor { color.withAlphaComponent(dark ? 0.22 : 0.25) }

    func swap(_ tier: SwapActivity) -> NSColor {
        switch tier {
        case .cold: pair(0x7482C9, 0x5661A8)
        case .trickle: pair(0xFFC53D, 0xB77400)
        case .scratching: pair(0xFF8A1F, 0xD2600A)
        case .grinding: pair(0xFF453A, 0xD92D20)
        }
    }

    func drag(_ tier: MemoryDrag) -> NSColor {
        switch tier {
        case .normal: primary
        case .tight: swap(.trickle)
        case .drag: swap(.scratching)
        case .high: swap(.grinding)
        }
    }

    /// Status pill text color.
    func status(_ status: MemoryStatus) -> NSColor {
        switch status {
        case .normal: secondary
        case .compressed: pair(0xB79CFF, 0x5B3FD1)
        case .tight: pair(0xFFC53D, 0x8A5700)
        case .drag: pair(0xFF8A1F, 0xA84A00)
        case .high: pair(0xFF453A, 0xD92D20)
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

    /// Piecewise blend through evenly spaced colors, `t` in 0...1.
    static func ramp(_ colors: [NSColor], at t: Double) -> NSColor {
        guard colors.count > 1 else { return colors.first ?? .white }
        let scaled = min(1, max(0, t)) * Double(colors.count - 1)
        let lower = min(colors.count - 2, Int(scaled))
        return mix(colors[lower], colors[lower + 1], scaled - Double(lower))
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
    (text as NSString).draw(in: rect, withAttributes: [
        .font: font, .foregroundColor: color,
        .paragraphStyle: docksideParagraphStyles[alignment] ?? docksideParagraphStyles[.left]!
    ])
}

extension NSView {
    var docksidePalette: DocksidePalette { DocksidePalette(effectiveAppearance) }
}
