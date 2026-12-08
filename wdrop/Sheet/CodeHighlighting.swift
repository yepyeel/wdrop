import AppKit
import Core
import SwiftUI

/// CB-27：大预览中代码的着色。颜色和 Xcode 的默认主题相近，浅色、深色模式各一套。
/// 3 万字的代码约 10 ms，由 `PreviewLoader` 在后台调用。
nonisolated enum CodeHighlighting {
    /// 分类为这些类目的文字已经知道是代码，只判断属于哪一类语法。
    static let codeCategories: Set<String> = ["source_code", "config_command"]

    private static let keyword = Color(light: rgb(0x9B2393), dark: rgb(0xFF7AB2))
    private static let string = Color(light: rgb(0xC41A16), dark: rgb(0xFF8170))
    private static let comment = Color(light: rgb(0x5D6C79), dark: rgb(0x7F8C98))
    private static let number = Color(light: rgb(0x1C00CF), dark: rgb(0xD9C97C))
    private static let tag = Color(light: rgb(0x0B4F79), dark: rgb(0x5DD8FF))
    private static let attribute = Color(light: rgb(0x815F03), dark: rgb(0xCC9768))

    /// 文字是代码时返回着色后的文字，否则返回 nil。
    /// - Parameters:
    ///   - text: 条目的全文，用来判断是不是代码。
    ///   - limit: 只为开头这么多个字着色，和大预览中显示的字数一致。
    static func highlighted(_ text: String, category: String?, limit: Int) -> AttributedString? {
        let isKnownCode = category.map(codeCategories.contains) ?? false
        guard let language = CodeSyntax.language(of: text, isKnownCode: isKnownCode) else { return nil }
        let shown = String(text.prefix(limit))
        var result = AttributedString()
        var cursor = shown.startIndex
        for token in CodeSyntax.tokens(in: shown, language: language) {
            if cursor < token.range.lowerBound {
                result += AttributedString(String(shown[cursor..<token.range.lowerBound]))
            }
            var part = AttributedString(String(shown[token.range]))
            part.swiftUI.foregroundColor = color(for: token.kind)
            result += part
            cursor = token.range.upperBound
        }
        if cursor < shown.endIndex {
            result += AttributedString(String(shown[cursor...]))
        }
        return result
    }

    private static func color(for kind: CodeSyntax.TokenKind) -> Color {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .comment: comment
        case .number: number
        case .tag: tag
        case .attribute: attribute
        }
    }

    private static func rgb(_ value: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
