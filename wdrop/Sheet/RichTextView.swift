import AppKit
import SwiftUI

/// CB-27、D-105：富文本用 TextKit 1 的 `NSTextView` 显示：表格（`NSTextTable`）、列表、引用和图片附件按原格式排版，
/// 可以选中复制。深色模式下由系统映射文字和底色（和「文本编辑」相同），浅色模式保持原色。
struct RichTextView: NSViewRepresentable {
    let text: NSAttributedString
    /// 底部悬浮的操作栏盖住的高度：滚到最后时正文停在它上面，滚动条仍然到底。
    var bottomInset: CGFloat = 0

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.textContainer?.replaceLayoutManager(RichTextLayoutManager())
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.usesAdaptiveColorMappingForDarkAppearance = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        // 和纯文本预览的边距一致（左右 28 pt、上下 24 pt，扣掉行首的 5 pt 内边距）。
        textView.textContainerInset = NSSize(width: 23, height: 24)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.delegate = context.coordinator

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // SH-12：顶部安全区由 SwiftUI 处理，不再叠加标题栏的内边距。
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -bottomInset, right: 0)
        scrollView.documentView = textView
        show(text, in: textView, coordinator: context.coordinator)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard context.coordinator.text !== text, let textView = scrollView.documentView as? NSTextView else { return }
        show(text, in: textView, coordinator: context.coordinator)
        textView.scroll(.zero)
    }

    private func show(_ text: NSAttributedString, in textView: NSTextView, coordinator: Coordinator) {
        coordinator.text = text
        textView.textStorage?.setAttributedString(text)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: NSAttributedString?

        /// D-13：只用默认浏览器或邮件 App 打开网页和邮件链接，其他协议不打开。
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            if let url, let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                NSWorkspace.shared.open(url)
            }
            return true
        }
    }
}

/// CB-27：行内代码（`RichTextDocument.inlineCode`）画圆角灰底，高度按代码的字体算，不铺满整行；
/// 颜色用系统的填充色，浅色和深色模式各自取值。在系统画完底色、选中范围和文字块以后、画文字以前画。
nonisolated final class RichTextLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, glyphsToShow.length > 0 else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let padding = RichTextDocument.inlineCodePadding
        NSColor.secondarySystemFill.setFill()
        storage.enumerateAttribute(RichTextDocument.inlineCode, in: characters) { value, range, _ in
            guard value != nil else { return }
            let glyphs = NSIntersectionRange(
                glyphRange(forCharacterRange: range, actualCharacterRange: nil), glyphsToShow)
            guard glyphs.length > 0 else { return }
            enumerateLineFragments(forGlyphRange: glyphs) { lineRect, _, container, lineGlyphs, _ in
                let part = NSIntersectionRange(glyphs, lineGlyphs)
                guard part.length > 0 else { return }
                let font =
                    storage.attribute(.font, at: self.characterIndexForGlyph(at: part.location), effectiveRange: nil)
                    as? NSFont ?? .monospacedSystemFont(ofSize: RichTextDocument.bodySize, weight: .regular)
                let bounds = self.boundingRect(forGlyphRange: part, in: container)
                let baseline = lineRect.minY + self.location(forGlyphAt: part.location).y
                let rect = CGRect(
                    x: bounds.minX - padding, y: baseline - font.ascender - 1,
                    width: bounds.width + padding, height: font.ascender - font.descender + 2
                ).offsetBy(dx: origin.x, dy: origin.y)
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            }
        }
    }
}
