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

    func provider(_ provider: UsageReading.Provider) -> NSColor {
        switch provider {
        case .claude: pair(0xD97757, 0xB04E2B)
        case .codex: pair(0x3FBFB2, 0x0E766E)
        case .gemini: pair(0xCF52FF, 0xAA1FE0)
        case .feed(let hex): feedColor(hex) ?? primary
        }
    }

    func swap(_ tier: SwapActivity) -> NSColor {
        switch tier {
        case .cold: pair(0x7C8AA5, 0x66738C)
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
