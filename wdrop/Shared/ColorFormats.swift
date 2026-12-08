import Foundation

/// U-05、SH-12：颜色查看中的 CSS 格式及其与黑白文字的 WCAG 2.1 对比度。
public nonisolated struct ColorInfo: Equatable, Sendable {
    public let red: Int
    public let green: Int
    public let blue: Int

    public init?(hex: String) {
        let hex = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = hex.wholeMatch(of: /#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})/) else { return nil }
        let digits = match.1
        let expanded = digits.count == 3 ? digits.map { "\($0)\($0)" }.joined() : String(digits)
        guard let value = Int(expanded, radix: 16) else { return nil }
        red = value >> 16
        green = (value >> 8) & 0xFF
        blue = value & 0xFF
    }

    public var hexString: String { String(format: "#%02X%02X%02X", red, green, blue) }
    public var rgbString: String { "rgb(\(red), \(green), \(blue))" }

    public var hslString: String {
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let chroma = maximum - minimum
        let sum = maximum + minimum
        let lightness = Int((Double(sum * 100) / 510).rounded())
        guard chroma > 0 else { return "hsl(0, 0%, \(lightness)%)" }

        let saturation = Int((Double(chroma * 100) / Double(255 - abs(sum - 255))).rounded())
        let offset: Int
        switch maximum {
        case red: offset = green - blue
        case green: offset = 2 * chroma + blue - red
        default: offset = 4 * chroma + red - green
        }
        let degrees = Double(60 * offset) / Double(chroma)
        let hue = Int((degrees < 0 ? degrees + 360 : degrees).rounded()) % 360
        return "hsl(\(hue), \(saturation)%, \(lightness)%)"
    }

    private var relativeLuminance: Double {
        func linear(_ component: Int) -> Double {
            let value = Double(component) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    public var whiteContrastRatio: Double { 1.05 / (relativeLuminance + 0.05) }
    public var blackContrastRatio: Double { (relativeLuminance + 0.05) / 0.05 }
    public var prefersWhiteText: Bool { whiteContrastRatio >= blackContrastRatio }
    public var bestContrastRatio: Double { max(whiteContrastRatio, blackContrastRatio) }

    public var wcagGrade: String? {
        switch bestContrastRatio {
        case 7...: "AAA"
        case 4.5...: "AA"
        case 3...: "AA Large"
        default: nil
        }
    }
}
