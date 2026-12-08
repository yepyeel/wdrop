import AppKit
import Core
import ImageIO

/// CB-27、D-105：查看窗口按原格式显示富文本。RTF / RTFD 用系统解析，HTML 用 Core 的 `HTMLRichText` 解析后在这里排版。
/// 字号按正文缩放到和纯文本相同的大小，标题等保持相对大小；颜色交给 `RichTextView` 的深色模式映射。
/// 只在后台调用，结果交给 TextKit 1（表格需要 `NSTextTable`）。
nonisolated enum RichTextDocument {
    /// 正文字号，和纯文本的大预览一致。
    static let bodySize: CGFloat = 15
    private static let minimumSize: CGFloat = 9
    private static let maximumSize: CGFloat = 64

    /// 行内代码（不在代码块中的 `<code>` 等）。由 `RichTextLayoutManager` 画圆角灰底，不用 `.backgroundColor`：
    /// 它只能画直角，还会铺满整行的高度。
    static let inlineCode = NSAttributedString.Key("wdrop.inlineCode")
    /// 行内代码的灰底比文字左右各宽出这么多，前后的字跟着让开（相当于 CSS 的左右内边距）。
    static let inlineCodePadding: CGFloat = 3

    // MARK: - RTF / RTFD

    /// 最多取 `limit` 个字（按字形簇计算，与页脚字数一致）。
    static func rtf(_ data: Data, isRTFD: Bool, limit: Int) -> NSMutableAttributedString? {
        let source =
            isRTFD
            ? NSAttributedString(rtfd: data, documentAttributes: nil)
            : NSAttributedString(rtf: data, documentAttributes: nil)
        guard let source, source.length > 0 else { return nil }
        let string = source.string
        let end = string.index(string.startIndex, offsetBy: limit, limitedBy: string.endIndex) ?? string.endIndex
        let length = min(string[..<end].utf16.count, source.length)
        let text = NSMutableAttributedString(
            attributedString: source.attributedSubstring(from: NSRange(location: 0, length: length)))
        scaleFonts(in: text)
        adaptColors(in: text)
        return text
    }

    /// 按字数占比最多的字号把正文缩放到 `bodySize`，其他字号按同样的比例缩放。
    private static func scaleFonts(in text: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: text.length)
        var counts: [CGFloat: Int] = [:]
        text.enumerateAttribute(.font, in: range) { value, range, _ in
            counts[(value as? NSFont)?.pointSize ?? 12, default: 0] += range.length
        }
        guard
            let dominant = counts.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) })?.key,
            dominant > 0
        else { return }
        let factor = bodySize / dominant
        text.enumerateAttribute(.font, in: range) { value, range, _ in
            let font = value as? NSFont ?? NSFont.systemFont(ofSize: 12)
            let size = clamped(font.pointSize * factor)
            text.addAttribute(
                .font, value: NSFont(descriptor: font.fontDescriptor, size: size) ?? NSFont.systemFont(ofSize: size),
                range: range)
        }
    }

    /// 网页常给整段文字加白底，接近白色或透明的底色去掉；文字和所在的表格、文字块都没有底色时，
    /// 接近白色的灰阶文字去掉颜色，从深色主题的 App 复制的白字在浅色模式下也看得见。
    /// 其他颜色保留，深色模式由 `NSTextView` 自动换色。
    private static func adaptColors(in text: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.backgroundColor, in: range) { value, range, _ in
            guard let color = (value as? NSColor)?.usingColorSpace(.sRGB), isIgnorableBackground(color) else { return }
            text.removeAttribute(.backgroundColor, range: range)
        }
        text.enumerateAttributes(in: range) { attributes, range, _ in
            let blocks = (attributes[.paragraphStyle] as? NSParagraphStyle)?.textBlocks ?? []
            guard attributes[.backgroundColor] == nil, !blocks.contains(where: hasVisibleBackground),
                let color = (attributes[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB), isNearWhite(color)
            else { return }
            text.removeAttribute(.foregroundColor, range: range)
        }
    }

    private static func hasVisibleBackground(_ block: NSTextBlock) -> Bool {
        block.backgroundColor.map { !isIgnorableBackground($0) } ?? false
    }

    // MARK: - 附件（RTFD 中的图片）

    struct Attachment {
        let range: NSRange
        let data: Data?
        let isFolder: Bool
    }

    /// 只读取普通文件的内容：文件夹附件读取内容会抛出 Objective-C 异常，让 App 退出。
    static func attachments(in text: NSAttributedString) -> [Attachment] {
        var result: [Attachment] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            if let contents = attachment.contents {
                result.append(Attachment(range: range, data: contents, isFolder: false))
            } else if let wrapper = attachment.fileWrapper {
                result.append(
                    Attachment(
                        range: range, data: wrapper.isRegularFile ? wrapper.regularFileContents : nil,
                        isFolder: wrapper.isDirectory))
            } else {
                result.append(Attachment(range: range, data: nil, isFolder: false))
            }
        }
        return result
    }

    static func isImage(_ data: Data?) -> Bool {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    enum Placeholder: String {
        case photo, doc, folder
    }

    /// 换成降采样后的图片，按窗口宽度缩小显示；`image` 为 nil 时只显示图标（超出预算的图片、其他文件和文件夹）。
    static func replaceAttachment(
        at range: NSRange, in text: NSMutableAttributedString, image: CGImage?, naturalSize: CGSize,
        placeholder kind: Placeholder
    ) {
        var attributes = text.attributes(at: range.location, effectiveRange: nil)
        attributes[.attachment] = nil
        let replacement: NSMutableAttributedString
        if let image {
            let attachment = FittingImageAttachment(
                image: NSImage(cgImage: image, size: naturalSize), naturalSize: naturalSize)
            replacement = NSMutableAttributedString(attachment: attachment)
        } else {
            let size = (attributes[.font] as? NSFont)?.pointSize ?? bodySize
            replacement = NSMutableAttributedString(attributedString: placeholder(kind.rawValue, size: size))
        }
        replacement.addAttributes(attributes, range: NSRange(location: 0, length: replacement.length))
        text.replaceCharacters(in: range, with: replacement)
    }

    /// D-13：不加载的图片和不显示的附件只留下一个图标。
    private static func placeholder(_ symbol: String, size: CGFloat) -> NSAttributedString {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .secondaryLabelColor))
        guard
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
        else { return NSAttributedString() }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: -size * 0.15), size: image.size)
        return NSAttributedString(attachment: attachment)
    }

    // MARK: - HTML

    static func html(_ document: HTMLRichText.Document) -> NSMutableAttributedString {
        let dominant = document.dominantFontSize ?? HTMLRichText.defaultFontSize
        var renderer = HTMLRenderer(scale: bodySize / CGFloat(dominant))
        for block in document.blocks {
            renderer.append(block)
        }
        let output = renderer.output
        if output.length > 0, (output.string as NSString).character(at: output.length - 1) == 0x0A {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }
        return output
    }

    private struct HTMLRenderer {
        typealias Paragraph = HTMLRichText.Paragraph

        let scale: CGFloat
        let output = NSMutableAttributedString()
        private let fonts = FontResolver()
        /// 连续的引用段落共用同一组文字块，左侧竖线才连成一条。
        private var quoteBlocks: [NSTextBlock] = []
        /// 表格的下边距不起作用，由表格后的第一段加段前距。
        private var followsTable = false
        private static let listIndent: CGFloat = 28

        init(scale: CGFloat) {
            self.scale = scale
        }

        mutating func append(_ block: HTMLRichText.Block) {
            switch block {
            case .paragraph(let paragraph):
                if quoteBlocks.count > paragraph.quoteLevel { quoteBlocks.removeSubrange(paragraph.quoteLevel...) }
                while quoteBlocks.count < paragraph.quoteLevel { quoteBlocks.append(Self.quoteBlock()) }
                var blocks = quoteBlocks
                if paragraph.role == .preformatted { blocks.append(Self.preformattedBlock()) }
                var spacingBefore: CGFloat = 0
                if followsTable {
                    // 在引用、代码块中时加在块的外面，竖线和底色才不会连到表格上。
                    if let outer = blocks.first {
                        outer.setWidth(bodySize * 0.6, type: .absoluteValueType, for: .margin, edge: .minY)
                    } else {
                        spacingBefore = bodySize * 0.6
                    }
                }
                appendParagraph(paragraph, blocks: blocks, isInCell: false, spacingBefore: spacingBefore)
                followsTable = false
            case .table(let table):
                quoteBlocks = []
                appendTable(table)
                followsTable = true
            case .rule:
                quoteBlocks = []
                appendRule()
                followsTable = false
            }
        }

        private func appendParagraph(
            _ paragraph: Paragraph, blocks: [NSTextBlock], isInCell: Bool, spacingBefore: CGFloat = 0
        ) {
            let content = NSMutableAttributedString()
            // 单元格有底色时保留文字颜色：深色表头上的白字去掉颜色后在浅色模式下看不清。
            let keepsTextColor = blocks.contains(where: hasVisibleBackground)
            if let marker = paragraph.listMarker {
                let firstStyle = paragraph.inlines.lazy.compactMap { inline -> HTMLRichText.Style? in
                    if case .text(_, let style) = inline { return style }
                    return nil
                }.first
                var markerStyle = HTMLRichText.Style()
                markerStyle.fontSize = firstStyle?.fontSize ?? HTMLRichText.defaultFontSize
                content.append(
                    NSAttributedString(string: "\t\(marker)\t", attributes: [.font: resolvedFont(for: markerStyle)]))
            }
            for inline in paragraph.inlines {
                switch inline {
                case .text(let text, let style):
                    var attributes = attributes(for: style, keepsTextColor: keepsTextColor)
                    // 网页给行内代码的底色写在样式表中，不加载（D-13）；自己写了底色的保留原来的。
                    if style.isCode, paragraph.role != .preformatted, attributes[.backgroundColor] == nil {
                        attributes[RichTextDocument.inlineCode] = true
                    }
                    content.append(NSAttributedString(string: text, attributes: attributes))
                case .image:
                    content.append(placeholder("photo", size: leadingFontSize(of: paragraph)))
                }
            }
            Self.padInlineCode(in: content)
            let lastFont =
                content.length > 0
                ? content.attribute(.font, at: content.length - 1, effectiveRange: nil) as? NSFont : nil
            content.append(
                NSAttributedString(string: "\n", attributes: [.font: lastFont ?? resolvedFont(for: .init())]))

            // 段落中的换行（<br>）在 TextKit 中也是分段：只有第一行带列表符号和段前距，最后一行带段后距。
            let string = content.string as NSString
            var lineStart = 0
            var isFirstLine = true
            while lineStart < string.length {
                let lineRange = string.lineRange(for: NSRange(location: lineStart, length: 0))
                let isLastLine = NSMaxRange(lineRange) >= string.length
                content.addAttribute(
                    .paragraphStyle,
                    value: paragraphStyle(
                        for: paragraph, blocks: blocks, isFirstLine: isFirstLine, isLastLine: isLastLine,
                        isInCell: isInCell, spacingBefore: spacingBefore),
                    range: lineRange)
                isFirstLine = false
                lineStart = NSMaxRange(lineRange)
            }
            output.append(content)
        }

        /// 换行不画灰底；每段行内代码的最后一个字和它前面的一个字各加一点字距，给灰底左右留出空间。
        /// 段首或紧跟在制表符（列表符号）后面时不加，灰底伸进段首的空白中。
        private static func padInlineCode(in content: NSMutableAttributedString) {
            let string = content.string as NSString
            let whole = NSRange(location: 0, length: string.length)
            for index in 0..<string.length where string.character(at: index) == 0x0A {
                content.removeAttribute(RichTextDocument.inlineCode, range: NSRange(location: index, length: 1))
            }
            var spans: [NSRange] = []
            content.enumerateAttribute(RichTextDocument.inlineCode, in: whole) { value, range, _ in
                if value != nil { spans.append(range) }
            }
            func addPadding(at index: Int) {
                let range = string.rangeOfComposedCharacterSequence(at: index)
                let kern = content.attribute(.kern, at: range.location, effectiveRange: nil) as? CGFloat ?? 0
                content.addAttribute(.kern, value: kern + RichTextDocument.inlineCodePadding, range: range)
            }
            for span in spans {
                addPadding(at: NSMaxRange(span) - 1)
                if span.location > 0, ![0x0A, 0x09].contains(string.character(at: span.location - 1)) {
                    addPadding(at: span.location - 1)
                }
            }
        }

        private func leadingFontSize(of paragraph: Paragraph) -> CGFloat {
            for case .text(_, let style) in paragraph.inlines {
                return clamped(CGFloat(style.fontSize) * scale)
            }
            return bodySize
        }

        private func paragraphStyle(
            for paragraph: Paragraph, blocks: [NSTextBlock], isFirstLine: Bool, isLastLine: Bool, isInCell: Bool,
            spacingBefore: CGFloat
        ) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.textBlocks = blocks
            style.lineSpacing = paragraph.role == .preformatted ? 2 : 4
            switch paragraph.alignment {
            case .center: style.alignment = .center
            case .right: style.alignment = .right
            case .justified: style.alignment = .justified
            case .left: style.alignment = .left
            case nil: style.alignment = .natural
            }
            if paragraph.listLevel > 0 {
                let textStart = CGFloat(paragraph.listLevel) * Self.listIndent
                style.headIndent = textStart
                style.firstLineHeadIndent =
                    isFirstLine && paragraph.listMarker != nil ? textStart - Self.listIndent : textStart
                style.tabStops = [
                    NSTextTab(textAlignment: .right, location: textStart - 8),
                    NSTextTab(textAlignment: .left, location: textStart),
                ]
            }
            if paragraph.role == .preformatted {
                // 等宽字体中 4 个字符的宽度
                style.defaultTabInterval = 4 * 0.6 * bodySize * 0.9
            }
            if isFirstLine {
                if case .heading = paragraph.role, !isInCell {
                    style.paragraphSpacingBefore = max(spacingBefore, bodySize * 0.6)
                } else {
                    style.paragraphSpacingBefore = spacingBefore
                }
            }
            if isLastLine {
                style.paragraphSpacing =
                    switch paragraph.role {
                    case .heading: isInCell ? 2 : bodySize * 0.4
                    case .preformatted: bodySize * 0.6
                    case .body: isInCell ? 2 : paragraph.listLevel > 0 ? 4 : bodySize * 0.6
                    }
            }
            return style
        }

        private func resolvedFont(for style: HTMLRichText.Style) -> NSFont {
            var size = CGFloat(style.fontSize) * scale
            if style.isMonospaced { size *= 0.9 }
            return fonts.font(for: style, size: clamped(size))
        }

        private func attributes(
            for style: HTMLRichText.Style, keepsTextColor: Bool
        ) -> [NSAttributedString.Key: Any] {
            let font = resolvedFont(for: style)
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            if style.isUnderlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.isStruckThrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            switch style.baseline {
            case .superscript: attributes[.baselineOffset] = font.pointSize * 0.45
            case .subscript: attributes[.baselineOffset] = -font.pointSize * 0.2
            case .normal: break
            }
            let background = style.backgroundColor.map(Self.color).flatMap { isIgnorableBackground($0) ? nil : $0 }
            if let background { attributes[.backgroundColor] = background }
            if let color = style.color.map(Self.color), keepsTextColor || background != nil || !isNearWhite(color) {
                attributes[.foregroundColor] = color
            }
            if let link = style.link { attributes[.link] = link }
            return attributes
        }

        private static func color(_ color: HTMLRichText.Color) -> NSColor {
            NSColor(
                srgbRed: CGFloat(color.red), green: CGFloat(color.green), blue: CGFloat(color.blue),
                alpha: CGFloat(color.alpha))
        }

        // MARK: 块

        /// 文字块不设宽度时缩到最窄，设为整行宽（边框和内边距在其中）。
        private static func fullWidthBlock() -> NSTextBlock {
            let block = NSTextBlock()
            block.setContentWidth(100, type: .percentageValueType)
            return block
        }

        private static func quoteBlock() -> NSTextBlock {
            let block = fullWidthBlock()
            block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
            block.setBorderColor(.tertiaryLabelColor, for: .minX)
            block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
            return block
        }

        private static func preformattedBlock() -> NSTextBlock {
            let block = fullWidthBlock()
            block.backgroundColor = .quaternarySystemFill
            block.setWidth(10, type: .absoluteValueType, for: .padding)
            return block
        }

        private func appendTable(_ table: HTMLRichText.Table) {
            let textTable = NSTextTable()
            textTable.numberOfColumns = table.columnCount
            textTable.collapsesBorders = true
            textTable.hidesEmptyCells = false
            textTable.setWidth(bodySize * 0.3, type: .absoluteValueType, for: .margin, edge: .minY)
            for cell in table.cells {
                let block = NSTextTableBlock(
                    table: textTable, startingRow: cell.row, rowSpan: cell.rowSpan, startingColumn: cell.column,
                    columnSpan: cell.columnSpan)
                block.setWidth(0.5, type: .absoluteValueType, for: .border)
                block.setBorderColor(.separatorColor)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(4, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(4, type: .absoluteValueType, for: .padding, edge: .maxY)
                block.verticalAlignment = .topAlignment
                if let background = cell.backgroundColor.map(Self.color), !isIgnorableBackground(background) {
                    block.backgroundColor = background
                }
                let paragraphs = cell.paragraphs.isEmpty ? [Paragraph()] : cell.paragraphs
                for paragraph in paragraphs {
                    appendParagraph(paragraph, blocks: [block], isInCell: true)
                }
            }
        }

        private func appendRule() {
            let block = Self.fullWidthBlock()
            block.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
            block.setBorderColor(.separatorColor, for: .maxY)
            block.setWidth(bodySize * 0.4, type: .absoluteValueType, for: .margin, edge: .minY)
            block.setWidth(bodySize * 0.8, type: .absoluteValueType, for: .margin, edge: .maxY)
            let style = NSMutableParagraphStyle()
            style.textBlocks = [block]
            output.append(
                NSAttributedString(
                    string: "\n", attributes: [.paragraphStyle: style, .font: NSFont.systemFont(ofSize: 2)]))
        }
    }

    /// D-105：HTML 的字体列表用本机已安装的第一个，通用字体名按 macOS 上浏览器的默认字体；都没有时用系统字体。
    /// 同一篇文档中按字体列表缓存查找结果。
    private final class FontResolver {
        private enum Choice {
            case system, monospacedSystem
            case design(NSFontDescriptor.SystemDesign)
            case family(String)
        }

        private var choices: [String: Choice?] = [:]

        func font(for style: HTMLRichText.Style, size: CGFloat) -> NSFont {
            let weight: NSFont.Weight = style.isBold ? .semibold : .regular
            let choice = style.fontFamily.flatMap(choice(for:)) ?? (style.isMonospaced ? .monospacedSystem : .system)
            let font: NSFont
            switch choice {
            case .system:
                font = .systemFont(ofSize: size, weight: weight)
            case .monospacedSystem:
                font = .monospacedSystemFont(ofSize: size, weight: weight)
            case .design(let design):
                let base = NSFont.systemFont(ofSize: size, weight: weight)
                font = base.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? base
            case .family(let family):
                let descriptor = NSFontDescriptor(fontAttributes: [.family: family])
                var traits: NSFontDescriptor.SymbolicTraits = []
                if style.isBold { traits.insert(.bold) }
                if style.isItalic { traits.insert(.italic) }
                // 字体没有这种粗斜组合时依次退回：只保留粗体、只保留斜体、常规。
                for candidate in [traits, traits.intersection(.bold), traits.intersection(.italic), []] {
                    if let font = NSFont(descriptor: descriptor.withSymbolicTraits(candidate), size: size) {
                        return font
                    }
                }
                return .systemFont(ofSize: size, weight: weight)
            }
            guard style.isItalic else { return font }
            return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? font
        }

        private func choice(for families: String) -> Choice? {
            if let cached = choices[families] { return cached }
            var result: Choice?
            for item in families.split(separator: ",") {
                let name = item.trimmingCharacters(in: CharacterSet(charactersIn: "\"'").union(.whitespacesAndNewlines))
                switch name {
                case "", "inherit", "initial", "unset", "cursive", "fantasy", "math", "emoji", "fangsong":
                    continue
                case "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif": result = .system
                case "sans-serif": result = .family("Helvetica")
                case "serif": result = .family("Times")
                case "monospace", "ui-monospace": result = .monospacedSystem
                case "ui-serif": result = .design(.serif)
                case "ui-rounded": result = .design(.rounded)
                default:
                    let match = NSFontDescriptor(fontAttributes: [.family: name])
                        .matchingFontDescriptor(withMandatoryKeys: [.family])
                    if let family = match?.object(forKey: .family) as? String { result = .family(family) }
                }
                if result != nil { break }
            }
            choices[families] = result
            return result
        }
    }

    // MARK: - 共用

    private static func clamped(_ size: CGFloat) -> CGFloat {
        min(max(size, minimumSize), maximumSize)
    }

    private static func isNearWhite(_ color: NSColor) -> Bool {
        guard let color = color.usingColorSpace(.sRGB) else { return false }
        let channels = [color.redComponent, color.greenComponent, color.blueComponent]
        return channels.min()! > 0.85 && channels.max()! - channels.min()! < 0.08
    }

    private static func isIgnorableBackground(_ color: NSColor) -> Bool {
        (color.usingColorSpace(.sRGB)?.alphaComponent ?? 1) < 0.05 || isNearWhite(color)
    }
}

/// CB-27：RTFD 中的图片按原尺寸显示，窗口放不下时按宽度等比缩小（TextKit 1 排版时询问）。
nonisolated final class FittingImageAttachment: NSTextAttachment {
    private let naturalSize: CGSize

    init(image: NSImage, naturalSize: CGSize) {
        self.naturalSize = naturalSize
        super.init(data: nil, ofType: nil)
        self.image = image
    }

    required init?(coder: NSCoder) {
        naturalSize = .zero
        super.init(coder: coder)
    }

    override func attachmentBounds(
        for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint,
        characterIndex charIndex: Int
    ) -> CGRect {
        guard naturalSize.width > 0, naturalSize.height > 0 else {
            return super.attachmentBounds(
                for: textContainer, proposedLineFragment: lineFrag, glyphPosition: position,
                characterIndex: charIndex)
        }
        let available = max(1, lineFrag.width - 2 * (textContainer?.lineFragmentPadding ?? 0))
        let scale = min(1, available / naturalSize.width)
        return CGRect(x: 0, y: 0, width: floor(naturalSize.width * scale), height: floor(naturalSize.height * scale))
    }
}
