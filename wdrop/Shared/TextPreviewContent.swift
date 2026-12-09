import AppKit
import Search

/// SE-06、D-51：只为卡片显示的短片段排版，匹配看不到时跳到匹配处。
enum TextPreviewContent {
    static let limit = 1_000
    static let horizontalPadding: CGFloat = 10
    static let lineSpacing: CGFloat = 4

    private static let previewFont = NSFont.systemFont(ofSize: PreviewLoader.textSize)
    private static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        return style
    }()

    private nonisolated final class CacheKey: NSObject {
        let cardSize: CardSize
        let terms: [String]
        let text: String
        private let cachedHash: Int

        init(cardSize: CardSize, terms: [String], text: String) {
            self.cardSize = cardSize
            self.terms = terms
            self.text = text
            var hasher = Hasher()
            hasher.combine(cardSize)
            hasher.combine(terms)
            hasher.combine(text)
            self.cachedHash = hasher.finalize()
        }

        override var hash: Int { cachedHash }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? CacheKey else { return false }
            return cachedHash == other.cachedHash && cardSize == other.cardSize && terms == other.terms
                && text == other.text
        }
    }

    private nonisolated final class CachedPreview {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let cache: NSCache<CacheKey, CachedPreview> = {
        let cache = NSCache<CacheKey, CachedPreview>()
        cache.countLimit = 400
        return cache
    }()

    /// D-97：界面闲置释放缓存时同步清空搜索高亮排版缓存。
    static func clearCache() {
        cache.removeAllObjects()
    }

    /// 判断搜索匹配是否已在当前预览前缀的可见行数内，避免常见情况下多读一遍整篇长文。
    static func hasVisibleMatch(
        in text: String, richText: AttributedString?, highlight: SearchHighlight, cardSize: CardSize
    ) -> Bool {
        let preview = richText ?? AttributedString(String(text.prefix(limit)))
        let displayed = String(preview.characters)
        guard let match = highlight.firstRange(in: displayed) else { return false }
        return isVisible(NSRange(match, in: displayed), in: preview, cardSize: cardSize)
    }

    static func make(
        text: String, richText: AttributedString?, highlight: SearchHighlight?, cardSize: CardSize,
        loadFullText: (() -> String?)? = nil
    ) -> AttributedString {
        if let highlight, richText == nil, loadFullText == nil {
            let key = CacheKey(cardSize: cardSize, terms: highlight.terms, text: text)
            if let cached = cache.object(forKey: key) {
                return cached.value
            }
            let built = build(text: text, richText: nil, highlight: highlight, cardSize: cardSize, loadFullText: nil)
            cache.setObject(CachedPreview(built), forKey: key)
            return built
        }
        return build(
            text: text, richText: richText, highlight: highlight, cardSize: cardSize, loadFullText: loadFullText)
    }

    private static func build(
        text: String, richText: AttributedString?, highlight: SearchHighlight?, cardSize: CardSize,
        loadFullText: (() -> String?)?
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

        // 同一行很长时保留约半行的上下文；二分查找最大合法回退步数（最多 7 次测宽替代 128 次线性测宽）。
        let contextWidth = (cardSize.size.width - horizontalPadding * 2) / 2
        let attributes: [NSAttributedString.Key: Any] = [.font: previewFont]
        var offsets: [String.Index] = [match.lowerBound]
        offsets.reserveCapacity(129)
        var cursor = match.lowerBound
        for _ in 0..<128 {
            guard cursor > lineStart else { break }
            cursor = text.index(before: cursor)
            offsets.append(cursor)
        }
        var lo = 0
        var hi = offsets.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            let width = (String(text[offsets[mid]..<match.lowerBound]) as NSString).size(withAttributes: attributes)
                .width
            if width <= contextWidth {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        var start = offsets[lo]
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
                storage.addAttribute(.font, value: previewFont, range: range)
            }
        }
        storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: all)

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
