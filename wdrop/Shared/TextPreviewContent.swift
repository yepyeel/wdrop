import AppKit
import Search

/// SE-06、D-51：只为卡片显示的短片段排版，匹配看不到时跳到匹配处。
enum TextPreviewContent {
    static let limit = 1_000
    static let horizontalPadding: CGFloat = 10
    static let lineSpacing: CGFloat = 4

    static func make(
        text: String, richText: AttributedString?, highlight: SearchHighlight?, cardSize: CardSize,
        loadFullText: (() -> String?)? = nil
    ) -> AttributedString {
        let preview = richText ?? AttributedString(String(text.prefix(limit)))
        guard let highlight else { return preview }

        // RTF 保留开头的空行，而搜索字段会去掉它们。必须按真正显示的文字和样式判断位置。
        let displayed = String(preview.characters)
        let displayedMatch = highlight.firstRange(in: displayed)
        if let displayedMatch, isVisible(NSRange(displayedMatch, in: displayed), in: preview, cardSize: cardSize) {
            return highlight.highlighting(preview)
        }

        // 匹配不在开头时，从全文截取，保留匹配之后的上下文。
        let text = loadFullText?() ?? text
        if let match = highlight.firstRange(in: text) {
            return highlight.highlighting(excerpt(of: text, match: match, cardSize: cardSize))
        }
        // 纯文本与 RTF 的内容可能不同，仍保留 RTF 中可高亮的匹配。
        if let displayedMatch {
            return highlight.highlighting(excerpt(of: displayed, match: displayedMatch, cardSize: cardSize))
        }
        return preview
    }

    private static func excerpt(of text: String, match: Range<String.Index>, cardSize: CardSize) -> String {
        let lineStart =
            text[..<match.lowerBound].lastIndex(where: \.isNewline).map(text.index(after:))
            ?? text.startIndex

        func candidate(from start: String.Index) -> (text: String, match: NSRange) {
            let snippet = "…" + String(text[start...].prefix(limit))
            let location = 1 + text[start..<match.lowerBound].utf16.count
            return (snippet, NSRange(location: location, length: text[match].utf16.count))
        }

        let line = candidate(from: lineStart)
        if isVisible(line.match, in: AttributedString(line.text), cardSize: cardSize) { return line.text }

        // 同一行很长时保留约半行的上下文；按实际字体测宽，有空格时从完整单词开始。
        var start = match.lowerBound
        let contextWidth = (cardSize.size.width - horizontalPadding * 2) / 2
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: PreviewLoader.textSize)]
        // 也限制字符数，避免大量零宽字符令测宽退化为全文扫描。
        for _ in 0..<128 {
            guard start > lineStart else { break }
            let previous = text.index(before: start)
            let context = NSAttributedString(string: String(text[previous..<match.lowerBound]), attributes: attributes)
            if context.size().width > contextWidth { break }
            start = previous
        }
        if start > lineStart, !text[text.index(before: start)].isWhitespace,
            let space = text[start..<match.lowerBound].firstIndex(where: \.isWhitespace)
        {
            start = text.index(after: space)
        }

        let context = candidate(from: start)
        if isVisible(context.match, in: AttributedString(context.text), cardSize: cardSize) { return context.text }
        return candidate(from: match.lowerBound).text
    }

    /// TextKit 使用预览的字体、字重和可用宽度折行。留出末行，避免 SwiftUI 的尾部省略盖住匹配。
    /// 输入只包含预览片段（纯文本最多 1,000 字，RTF 最多 2,000 UTF-16 单元），不为全文排版。
    private static func isVisible(_ match: NSRange, in text: AttributedString, cardSize: CardSize) -> Bool {
        let storage = NSTextStorage(attributedString: NSAttributedString(text))
        guard match.length > 0, NSMaxRange(match) <= storage.length else { return false }
        let all = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.font, in: all) { font, range, _ in
            if font == nil {
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: PreviewLoader.textSize), range: range)
            }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        storage.addAttribute(.paragraphStyle, value: paragraph, range: all)

        let container = NSTextContainer(
            size: CGSize(width: cardSize.size.width - horizontalPadding * 2, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = max(cardSize.textLineLimit - 1, 1)
        container.lineBreakMode = .byWordWrapping
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let visible = layout.glyphRange(for: container)
        let glyphs = layout.glyphRange(forCharacterRange: match, actualCharacterRange: nil)
        return glyphs.length > 0 && NSIntersectionRange(visible, glyphs) == glyphs
    }
}
