import Foundation

/// CB-27、D-105：把剪贴板中的 HTML 转成查看窗口显示用的结构（段落、标题、列表、引用、预格式化文本、表格和文字样式），
/// 由 App 用 TextKit 排版。D-13：和 `HTMLText` 一样只解析本地文档树，不加载图片和样式表，不执行脚本；
/// 图片只留下位置，链接只保留 http、https 和 mailto。
public enum HTMLRichText {
    /// 浏览器的默认字号（CSS px）。没有写字号的文字按它计算。
    public static let defaultFontSize = 16.0

    public struct Document: Equatable, Sendable {
        public var blocks: [Block]

        /// 按字数占比最多的字号（CSS px）。App 按它把正文缩放到统一的大小，标题等保持相对大小。
        public var dominantFontSize: Double? {
            var counts: [Double: Int] = [:]
            func add(_ paragraph: Paragraph) {
                for case .text(let text, let style) in paragraph.inlines {
                    let count = text.unicodeScalars.count { !$0.properties.isWhitespace }
                    if count > 0 { counts[style.fontSize, default: 0] += count }
                }
            }
            for block in blocks {
                switch block {
                case .paragraph(let paragraph): add(paragraph)
                case .table(let table): table.cells.flatMap(\.paragraphs).forEach(add)
                case .rule: break
                }
            }
            return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key
        }
    }

    public enum Block: Equatable, Sendable {
        case paragraph(Paragraph)
        case table(Table)
        /// `<hr>`
        case rule
    }

    public struct Paragraph: Equatable, Sendable {
        public enum Role: Equatable, Sendable {
            case body
            /// `<h1>`–`<h6>`
            case heading(Int)
            /// `<pre>`：保留空格和换行，等宽字体。
            case preformatted
        }

        public enum Alignment: Equatable, Sendable {
            case left, center, right, justified
        }

        public var inlines: [Inline] = []
        public var role = Role.body
        /// 所在列表的层级，0 表示不在列表中。
        public var listLevel = 0
        /// 列表项第一段前的符号（如 `•`、`3.`）；同一项的后续段落为 nil，只缩进。
        public var listMarker: String?
        /// 所在引用（`<blockquote>`）的层级。
        public var quoteLevel = 0
        public var alignment: Alignment?

        public init(
            inlines: [Inline] = [], role: Role = .body, listLevel: Int = 0, listMarker: String? = nil,
            quoteLevel: Int = 0, alignment: Alignment? = nil
        ) {
            self.inlines = inlines
            self.role = role
            self.listLevel = listLevel
            self.listMarker = listMarker
            self.quoteLevel = quoteLevel
            self.alignment = alignment
        }

        /// 段落的文字；图片用 U+FFFC 占位。
        public var text: String {
            inlines.map {
                switch $0 {
                case .text(let text, _): text
                case .image: "\u{FFFC}"
                }
            }.joined()
        }
    }

    public enum Inline: Equatable, Sendable {
        /// 文字中的 `\n` 是 `<br>` 或保留空白的换行，不另起段落。
        case text(String, Style)
        /// `<img>`：不加载图片（D-13），只留下位置。
        case image(alt: String?)
    }

    public struct Style: Equatable, Hashable, Sendable {
        public enum Baseline: Hashable, Sendable {
            case normal, superscript, `subscript`
        }

        public var isBold = false
        public var isItalic = false
        public var isUnderlined = false
        public var isStruckThrough = false
        public var isMonospaced = false
        /// 在 `<code>`、`<kbd>`、`<samp>` 中。不在 `<pre>` 中时 App 给它加灰底，网页的样式表不加载，原来的底色拿不到。
        public var isCode = false
        /// CSS 的字体列表（已转成小写），由 App 选用本机已安装的第一个。
        public var fontFamily: String?
        /// 字号，CSS px。
        public var fontSize = HTMLRichText.defaultFontSize
        public var baseline = Baseline.normal
        public var color: Color?
        public var backgroundColor: Color?
        public var link: URL?

        public init() {}
    }

    /// sRGB，各分量 0–1。
    public struct Color: Equatable, Hashable, Sendable {
        public var red: Double
        public var green: Double
        public var blue: Double
        public var alpha: Double

        public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
            self.red = red
            self.green = green
            self.blue = blue
            self.alpha = alpha
        }
    }

    public struct Table: Equatable, Sendable {
        public struct Cell: Equatable, Sendable {
            public var paragraphs: [Paragraph]
            public var row: Int
            public var column: Int
            public var rowSpan = 1
            public var columnSpan = 1
            public var isHeader = false
            public var backgroundColor: Color?
        }

        /// 按行、列的顺序排列。
        public var cells: [Cell]
        public var columnCount: Int
    }

    /// 最多取 `limit` 个字；解析失败或没有可显示的内容时返回 nil。
    public static func document(from data: Data, limit: Int) -> Document? {
        guard limit > 0, let html = HTMLText.decode(data),
            let xml = try? XMLDocument(
                xmlString: prepare(html),
                options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]),
            let root = xml.rootElement()
        else { return nil }
        let builder = Builder(limit: limit)
        builder.visit(root, style: Style(), preservesWhitespace: false)
        builder.closeParagraph()
        return builder.blocks.isEmpty ? nil : Document(blocks: builder.blocks)
    }
}

// MARK: - 预处理

extension HTMLRichText {
    /// 系统的 tidy 只认识 HTML4：不认识的 HTML5 块级元素会被去掉标签、只留文字，换成 `div` 保留分段；
    /// `<mark>` 换成带标记的 `span`。
    private static let renamedElements: [String: String] = [
        "article": "div", "aside": "div", "details": "div", "dialog": "div", "figcaption": "div", "figure": "div",
        "footer": "div", "header": "div", "hgroup": "div", "main": "div", "nav": "div", "section": "div",
        "summary": "div", "mark": "span",
    ]
    static let markAttribute = "data-wdrop-mark"

    /// 交给 tidy 之前改写标签名，并把文字中的换行、制表符和连续空格写成字符引用：
    /// tidy 会合并 `<pre>` 以外的空白，`white-space: pre-wrap` 的内容需要原样保留，是否合并由解析时按样式决定。
    /// 只有空白的片段（标签之间的排版空白）在保留空白的元素以外不改，以免 tidy 把它当成表格中的文字。
    static func prepare(_ html: String) -> String {
        let scalars = html.unicodeScalars
        let endIndex = scalars.endIndex
        var output = ""
        output.reserveCapacity(html.utf8.count)
        var index = scalars.startIndex
        var preDepth = 0
        /// 进入样式中写了保留空白（`white-space: pre`、`pre-wrap` 等）的元素以后，按嵌套顺序记下还没有结束的元素；
        /// 关闭标签退到最近的同名元素，同名标签嵌套时不会提前结束外层的保留空白。
        var openElements: [(name: String, preserves: Bool)] = []
        var preservingCount = 0

        @inline(__always)
        func isLetter(_ scalar: UnicodeScalar) -> Bool {
            (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z")
        }
        @inline(__always)
        func isWhitespace(_ scalar: UnicodeScalar) -> Bool {
            scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0C}"
        }
        @inline(__always)
        func isTagStart(_ position: String.UnicodeScalarView.Index) -> Bool {
            guard scalars[position] == "<" else { return false }
            let nextPos = scalars.index(after: position)
            guard nextPos < endIndex else { return false }
            let next = scalars[nextPos]
            return isLetter(next) || next == "/" || next == "!" || next == "?"
        }
        func appendText(_ range: Range<String.UnicodeScalarView.Index>) {
            let preserves = preDepth > 0 || preservingCount > 0
            if !preserves && scalars[range].allSatisfy(isWhitespace) {
                output.append(contentsOf: html[range])
                return
            }
            var position = range.lowerBound
            var copyStart = position
            var previousWasWhitespace = false
            while position < range.upperBound {
                let scalar = scalars[position]
                let nextPos = scalars.index(after: position)
                let currentIsWhitespace = isWhitespace(scalar)
                if currentIsWhitespace, scalar != "\u{0C}" {
                    let isRun = previousWasWhitespace || (nextPos < range.upperBound && isWhitespace(scalars[nextPos]))
                    if scalar != " " || isRun || preserves {
                        if copyStart < position {
                            output.append(contentsOf: html[copyStart..<position])
                        }
                        switch scalar {
                        case " ": output.append("&#32;")
                        case "\t": output.append("&#9;")
                        case "\n": output.append("&#10;")
                        case "\r": output.append("&#13;")
                        default: output.append("&#\(scalar.value);")
                        }
                        copyStart = nextPos
                    }
                }
                previousWasWhitespace = currentIsWhitespace
                position = nextPos
            }
            if copyStart < range.upperBound {
                output.append(contentsOf: html[copyStart..<range.upperBound])
            }
        }

        while index < endIndex {
            guard isTagStart(index) else {
                var end = scalars.index(after: index)
                while end < endIndex, !isTagStart(end) { end = scalars.index(after: end) }
                appendText(index..<end)
                index = end
                continue
            }
            let p1 = scalars.index(after: index)
            if scalars[p1] == "!" {
                let p2 = scalars.index(after: p1)
                if p2 < endIndex && scalars[p2] == "-" {
                    let p3 = scalars.index(after: p2)
                    if p3 < endIndex && scalars[p3] == "-" {
                        var end = scalars.index(after: p3)
                        while end < endIndex {
                            let e1 = scalars.index(after: end)
                            guard e1 < endIndex else {
                                end = endIndex
                                break
                            }
                            let e2 = scalars.index(after: e1)
                            guard e2 < endIndex else {
                                end = endIndex
                                break
                            }
                            if scalars[end] == "-" && scalars[e1] == "-" && scalars[e2] == ">" {
                                end = scalars.index(after: e2)
                                break
                            }
                            end = e1
                        }
                        output.append(contentsOf: html[index..<end])
                        index = end
                        continue
                    }
                }
            }
            var end = p1
            var quote: UnicodeScalar?
            var prevScalar: UnicodeScalar = "<"
            while end < endIndex {
                let scalar = scalars[end]
                if let activeQuote = quote {
                    if scalar == activeQuote { quote = nil }
                } else if scalar == "\"" || scalar == "'" {
                    quote = scalar
                } else if scalar == ">" {
                    end = scalars.index(after: end)
                    break
                }
                prevScalar = scalar
                end = scalars.index(after: end)
            }
            let isClosing = scalars[p1] == "/"
            let nameStart = isClosing ? scalars.index(after: p1) : p1
            var nameEnd = nameStart
            while nameEnd < end, isLetter(scalars[nameEnd]) { nameEnd = scalars.index(after: nameEnd) }
            let rawName = html[nameStart..<nameEnd]
            let isSelfClosing = prevScalar == "/" && end > p1
            // 仅在必要时小写化标签名，避免常见短标签反复分配。
            let name = rawName.isEmpty ? "" : rawName.lowercased()
            if name == "pre" || name == "listing" || name == "xmp" {
                if isClosing {
                    preDepth = max(0, preDepth - 1)
                } else if !isSelfClosing {
                    preDepth += 1
                }
            }
            if isClosing {
                if preservingCount > 0, let last = openElements.lastIndex(where: { $0.name == name }) {
                    preservingCount -= openElements[last...].count(where: \.preserves)
                    openElements.removeSubrange(last...)
                }
            } else if !isSelfClosing, !name.isEmpty, !voidElements.contains(name) {
                let preserves = Self.preservesWhitespace(inTag: html[nameEnd..<end])
                // 保留空白的区域以外不需要记录；嵌套过深时不再记录普通元素，避免异常的 HTML 拖慢解析。
                if preserves || (preservingCount > 0 && openElements.count < 1_000) {
                    openElements.append((name, preserves))
                    if preserves { preservingCount += 1 }
                }
            }
            if let renamed = renamedElements[name], nameEnd < end {
                output.append(contentsOf: html[index..<nameStart])
                output.append(renamed)
                if name == "mark", !isClosing {
                    output.append(" ")
                    output.append(markAttribute)
                    output.append("=\"\"")
                }
                output.append(contentsOf: html[nameEnd..<end])
            } else {
                output.append(contentsOf: html[index..<end])
            }
            index = end
        }
        return output
    }

    /// 没有结束标签的元素。
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    ]

    private static let whiteSpacePropertyBytes: [UInt8] = Array("white-space".utf8)
    private static let preValueBytes: [UInt8] = Array("pre".utf8)
    private static let breakSpacesValueBytes: [UInt8] = Array("break-spaces".utf8)

    /// 标签的属性中是否写了保留空白的 `white-space`（零分配 ASCII 扫描）。
    private static func preservesWhitespace(inTag attributes: Substring) -> Bool {
        let utf8 = attributes.utf8
        let propLen = whiteSpacePropertyBytes.count
        guard utf8.count >= propLen + 4 else { return false }
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            let b = utf8[index]
            if (b | 0x20) == UInt8(ascii: "w") {
                var probe = index
                var matched = true
                for expected in whiteSpacePropertyBytes {
                    guard probe < end else {
                        matched = false
                        break
                    }
                    var actual = utf8[probe]
                    if actual >= 0x41 && actual <= 0x5A { actual &+= 0x20 }
                    if actual != expected {
                        matched = false
                        break
                    }
                    probe = utf8.index(after: probe)
                }
                if matched {
                    while probe < end, utf8[probe] == UInt8(ascii: " ") || utf8[probe] == UInt8(ascii: ":") {
                        probe = utf8.index(after: probe)
                    }
                    func hasPrefix(_ target: [UInt8]) -> Bool {
                        var cursor = probe
                        for expected in target {
                            guard cursor < end else { return false }
                            var actual = utf8[cursor]
                            if actual >= 0x41 && actual <= 0x5A { actual &+= 0x20 }
                            if actual != expected { return false }
                            cursor = utf8.index(after: cursor)
                        }
                        return true
                    }
                    return hasPrefix(preValueBytes) || hasPrefix(breakSpacesValueBytes)
                }
            }
            index = utf8.index(after: index)
        }
        return false
    }
}

// MARK: - 解析

extension HTMLRichText {
    /// 不显示的元素，连同其中的文字一起跳过。
    fileprivate static let ignoredElements: Set<String> = [
        "head", "script", "style", "template", "noscript", "iframe", "object", "embed", "canvas", "svg", "video",
        "audio", "input", "select", "textarea", "meta", "link", "title", "map", "area", "datalist",
    ]
    /// 可以用 `display` 改成行内显示的块级元素。
    fileprivate static let genericBlockElements: Set<String> = [
        "address", "article", "aside", "body", "center", "details", "dialog", "div", "dl", "dt", "fieldset",
        "figcaption", "figure", "footer", "form", "header", "hgroup", "html", "legend", "main", "nav", "p", "section",
        "summary",
    ]
    /// 有固定排版含义的块级元素；嵌套表格的行和单元格也按块处理。
    fileprivate static let structuralBlockElements: Set<String> = [
        "blockquote", "caption", "dd", "dir", "h1", "h2", "h3", "h4", "h5", "h6", "li", "listing", "menu", "ol",
        "plaintext", "pre", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul", "xmp",
    ]
    fileprivate static let blockDisplays: Set<String> = [
        "block", "flex", "grid", "list-item", "table", "table-row", "table-cell", "flow-root",
    ]
    fileprivate static let inlineDisplays: Set<String> = [
        "inline", "inline-block", "inline-flex", "inline-grid", "contents",
    ]
    /// 浏览器默认样式中标题相对正文的大小。
    fileprivate static let headingScales: [Double] = [2, 1.5, 1.17, 1, 0.83, 0.67]
    /// `<font size>` 1–7 对应的字号（CSS px）。
    fileprivate static let fontTagSizes: [Double] = [10, 13, 16, 18, 24, 32, 48]
    /// 超过这些数量的表格不用 `NSTextTable` 排版，改为每行一段、单元格之间用制表符分隔。
    fileprivate static let maximumColumns = 64
    fileprivate static let maximumCells = 2_000
    /// 剪贴板中的数字可能非常大，先限定范围再参与计算，避免整数溢出让 App 退出。
    fileprivate static let listNumberRange = -1_000_000...1_000_000

    fileprivate final class Builder {
        struct Context {
            var role = Paragraph.Role.body
            var listLevel = 0
            var quoteLevel = 0
            var alignment: Paragraph.Alignment?
        }

        enum MarkerType {
            case none, bulletByDepth, disc, circle, square, decimal, lowerAlpha, upperAlpha, lowerRoman, upperRoman
        }

        struct ListState {
            var isOrdered: Bool
            var next: Int
            var type: MarkerType
        }

        let limit: Int
        private var count = 0
        private(set) var blocks: [Block] = []
        private var paragraph: Paragraph?
        private var context = Context()
        private var lists: [ListState] = []
        private var pendingMarker: String?
        private var tableDepth = 0
        /// 段落末尾的空格可能在段尾被去掉，等后面还有文字时再计入字数。
        private var uncountedSpace = false

        init(limit: Int) {
            self.limit = limit
        }

        private var isFull: Bool { count >= limit }

        func visit(_ node: XMLNode, style: Style, preservesWhitespace: Bool) {
            guard !isFull else { return }
            switch node.kind {
            case .text:
                appendText(node.stringValue ?? "", style: style, preservesWhitespace: preservesWhitespace)
            case .element:
                if let element = node as? XMLElement {
                    visit(element, inherited: style, preservesWhitespace: preservesWhitespace)
                }
            default:
                break
            }
        }

        private func visitChildren(of element: XMLElement, style: Style, preservesWhitespace: Bool) {
            for child in element.children ?? [] {
                guard !isFull else { return }
                visit(child, style: style, preservesWhitespace: preservesWhitespace)
            }
        }

        private func visit(_ element: XMLElement, inherited: Style, preservesWhitespace: Bool) {
            let name = element.tagName
            guard !HTMLRichText.ignoredElements.contains(name) else { return }
            let css = HTMLRichText.declarations(element.attribute("style"))
            guard !HTMLRichText.isHidden(element, css: css) else { return }
            let display = css["display"]

            var style = inherited
            HTMLRichText.applyTagStyle(name, element: element, to: &style)
            HTMLRichText.apply(css, to: &style, parentFontSize: inherited.fontSize)
            var preserves = preservesWhitespace
            if let whiteSpace = css["white-space"] {
                preserves = whiteSpace.hasPrefix("pre") || whiteSpace == "break-spaces"
            }

            switch name {
            case "br":
                appendText("\n", style: style, preservesWhitespace: true)
                return
            case "img":
                appendImage(alt: element.attribute("alt"))
                return
            case "hr":
                closeParagraph()
                if tableDepth == 0 { blocks.append(.rule) }
                return
            case "table" where tableDepth == 0:
                appendTable(element, style: style)
                return
            default:
                break
            }

            let isBlock: Bool
            if HTMLRichText.structuralBlockElements.contains(name) {
                isBlock = true
            } else if let display, HTMLRichText.blockDisplays.contains(display) {
                isBlock = true
            } else if let display, HTMLRichText.inlineDisplays.contains(display) {
                isBlock = false
            } else {
                isBlock = HTMLRichText.genericBlockElements.contains(name)
            }
            guard isBlock else {
                visitChildren(of: element, style: style, preservesWhitespace: preserves)
                return
            }

            closeParagraph()
            let savedContext = context
            let savedListCount = lists.count
            if let alignment = HTMLRichText.alignment(of: element, css: css) {
                context.alignment = alignment
            }
            switch name {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                context.role = .heading(Int(String(name.last!)) ?? 1)
            case "pre", "listing", "xmp", "plaintext":
                context.role = .preformatted
                if css["white-space"] == nil { preserves = true }
            case "blockquote":
                context.quoteLevel += 1
            case "ul", "ol", "menu", "dir":
                context.listLevel += 1
                lists.append(listState(for: element, isOrdered: name == "ol", css: css))
            case "li":
                if lists.isEmpty { context.listLevel += 1 }
                pendingMarker = nextMarker(for: element)
            case "dd":
                context.listLevel += 1
            default:
                break
            }
            visitChildren(of: element, style: style, preservesWhitespace: preserves)
            closeParagraph()
            context = savedContext
            if lists.count > savedListCount { lists.removeSubrange(savedListCount...) }
            if name == "li" { pendingMarker = nil }
        }

        // MARK: 列表

        private func listState(for element: XMLElement, isOrdered: Bool, css: [String: String]) -> ListState {
            var type: MarkerType = isOrdered ? .decimal : .bulletByDepth
            switch element.attribute("type") {
            case "a": type = .lowerAlpha
            case "A": type = .upperAlpha
            case "i": type = .lowerRoman
            case "I": type = .upperRoman
            case "1": type = .decimal
            case "disc": type = .disc
            case "circle": type = .circle
            case "square": type = .square
            default: break
            }
            switch css["list-style-type"] ?? css["list-style"]?.split(separator: " ").first.map(String.init) {
            case "none": type = .none
            case "disc": type = .disc
            case "circle": type = .circle
            case "square": type = .square
            case "decimal", "decimal-leading-zero": type = .decimal
            case "lower-alpha", "lower-latin": type = .lowerAlpha
            case "upper-alpha", "upper-latin": type = .upperAlpha
            case "lower-roman": type = .lowerRoman
            case "upper-roman": type = .upperRoman
            default: break
            }
            let start = HTMLRichText.integer(element.attribute("start"), in: HTMLRichText.listNumberRange) ?? 1
            return ListState(isOrdered: isOrdered, next: start, type: type)
        }

        private func nextMarker(for item: XMLElement) -> String? {
            guard var list = lists.last else { return "•" }
            if let value = HTMLRichText.integer(item.attribute("value"), in: HTMLRichText.listNumberRange) {
                list.next = value
            }
            let number = list.next
            list.next = min(list.next + 1, HTMLRichText.listNumberRange.upperBound)
            lists[lists.count - 1] = list
            switch list.type {
            case .none: return nil
            case .disc: return "•"
            case .circle: return "◦"
            case .square: return "▪"
            case .bulletByDepth:
                let depth = lists.count { !$0.isOrdered }
                return depth <= 1 ? "•" : depth == 2 ? "◦" : "▪"
            case .decimal: return "\(number)."
            case .lowerAlpha: return HTMLRichText.alphabetic(number).lowercased() + "."
            case .upperAlpha: return HTMLRichText.alphabetic(number) + "."
            case .lowerRoman: return HTMLRichText.roman(number).lowercased() + "."
            case .upperRoman: return HTMLRichText.roman(number) + "."
            }
        }

        // MARK: 表格

        private func appendTable(_ table: XMLElement, style: Style) {
            closeParagraph()
            var rows: [XMLElement] = []
            for child in table.elementChildren where !HTMLRichText.isHidden(child) {
                switch child.tagName {
                case "tr": rows.append(child)
                case "thead", "tbody", "tfoot":
                    rows += child.elementChildren.filter { $0.tagName == "tr" && !HTMLRichText.isHidden($0) }
                case "caption":
                    let savedContext = context
                    context.alignment = .center
                    visitChildren(of: child, style: style, preservesWhitespace: false)
                    closeParagraph()
                    context = savedContext
                default: break
                }
            }
            tableDepth += 1
            defer { tableDepth -= 1 }

            // 先排出各单元格的行列位置；列数或单元格数超出上限时整张表改为文字，不丢掉多出的列。
            struct Slot {
                let cell: XMLElement
                let row: Int
                let column: Int
                let rowSpan: Int
                let columnSpan: Int
            }
            var slots: [Slot] = []
            // 每列当前被跨行单元格占用的结束行号（半开区间）；按行递增扫描，单列占用的未来行必为连续区间，O(cols) 替代 O(rowSpan * cols)。
            var occupiedUntilRow = [Int](repeating: 0, count: HTMLRichText.maximumColumns)
            for (rowIndex, row) in rows.enumerated() {
                var column = 0
                for cell in HTMLRichText.cells(of: row) {
                    while column < HTMLRichText.maximumColumns && occupiedUntilRow[column] > rowIndex { column += 1 }
                    let columnSpan = HTMLRichText.integer(cell.attribute("colspan"), in: 1...1_000) ?? 1
                    let remainingRows = rows.count - rowIndex
                    let requestedRows = HTMLRichText.integer(cell.attribute("rowspan"), in: 0...65_534) ?? 1
                    let rowSpan = requestedRows == 0 ? remainingRows : min(requestedRows, remainingRows)
                    guard column + columnSpan <= HTMLRichText.maximumColumns, slots.count < HTMLRichText.maximumCells
                    else {
                        appendTableAsText(rows, style: style)
                        return
                    }
                    let endRow = rowIndex + rowSpan
                    for spannedColumn in column..<(column + columnSpan) {
                        if endRow > occupiedUntilRow[spannedColumn] {
                            occupiedUntilRow[spannedColumn] = endRow
                        }
                    }
                    slots.append(
                        Slot(cell: cell, row: rowIndex, column: column, rowSpan: rowSpan, columnSpan: columnSpan))
                    column += columnSpan
                }
            }

            var cells: [Table.Cell] = []
            cells.reserveCapacity(slots.count)
            var cachedRowIndex = -1
            var cachedRowBackground: Color?
            for slot in slots {
                guard !isFull else { break }
                if slot.row != cachedRowIndex {
                    cachedRowIndex = slot.row
                    let row = rows[slot.row]
                    cachedRowBackground =
                        HTMLRichText.declarations(row.attribute("style"))["background-color"].flatMap(Color.init(css:))
                        ?? row.attribute("bgcolor").flatMap(Color.init(css:))
                }
                let isHeader = slot.cell.tagName == "th"
                let (paragraphs, background) = collect(slot.cell, style: style, isHeader: isHeader)
                cells.append(
                    Table.Cell(
                        paragraphs: paragraphs, row: slot.row, column: slot.column, rowSpan: slot.rowSpan,
                        columnSpan: slot.columnSpan, isHeader: isHeader,
                        backgroundColor: background ?? cachedRowBackground))
            }
            guard let columnCount = cells.map({ $0.column + $0.columnSpan }).max() else { return }
            blocks.append(.table(Table(cells: cells, columnCount: columnCount)))
        }

        /// 过宽或过大的表格：每行一段，单元格的文字之间用制表符分隔，和复制的纯文本一致。
        private func appendTableAsText(_ rows: [XMLElement], style: Style) {
            for row in rows {
                guard !isFull else { return }
                // 读取单元格时会计入字数，整行写入时再计一次；先恢复，让每个显示的字符和制表符只计一次。
                let countBeforeRow = count
                var texts: [String] = []
                for cell in HTMLRichText.cells(of: row) {
                    guard !isFull else { break }
                    let (paragraphs, _) = collect(cell, style: style, isHeader: false)
                    texts.append(
                        paragraphs.map(\.text).joined(separator: " ")
                            .replacing("\u{FFFC}", with: "").replacing("\n", with: " "))
                }
                count = countBeforeRow
                closeParagraph()
                appendText(texts.joined(separator: "\t"), style: style, preservesWhitespace: true)
                closeParagraph()
            }
        }

        /// 单元格中的段落单独收集；嵌套的表格按普通的块排列。
        private func collect(_ cell: XMLElement, style: Style, isHeader: Bool) -> ([Paragraph], Color?) {
            let saved = (blocks, context, lists, pendingMarker)
            blocks = []
            context = Context()
            lists = []
            pendingMarker = nil
            let css = HTMLRichText.declarations(cell.attribute("style"))
            context.alignment = HTMLRichText.alignment(of: cell, css: css) ?? (isHeader ? .center : nil)
            var cellStyle = style
            if isHeader { cellStyle.isBold = true }
            HTMLRichText.apply(css, to: &cellStyle, parentFontSize: style.fontSize)
            // 单元格的底色画在整个格子上，不加在文字上。
            let background = cellStyle.backgroundColor != style.backgroundColor ? cellStyle.backgroundColor : nil
            cellStyle.backgroundColor = style.backgroundColor
            let preserves = css["white-space"].map { $0.hasPrefix("pre") || $0 == "break-spaces" } ?? false
            visitChildren(of: cell, style: cellStyle, preservesWhitespace: preserves)
            closeParagraph()
            let paragraphs = blocks.compactMap { block -> Paragraph? in
                if case .paragraph(let paragraph) = block { return paragraph }
                return nil
            }
            (blocks, context, lists, pendingMarker) = saved
            return (paragraphs, background ?? cell.attribute("bgcolor").flatMap(Color.init(css:)))
        }

        // MARK: 段落和文字

        private func ensureParagraph() {
            guard paragraph == nil else { return }
            paragraph = Paragraph(
                role: context.role, listLevel: context.listLevel, listMarker: pendingMarker,
                quoteLevel: context.quoteLevel, alignment: context.alignment)
            pendingMarker = nil
        }

        /// 当前段落是否以空格或换行结尾：行首和空格后的空白按 HTML 的规则合并掉。
        private var endsWithWhitespace: Bool {
            guard let last = paragraph?.inlines.last else { return true }
            guard case .text(let text, _) = last else { return false }
            return text.last == " " || text.last == "\n"
        }

        private func appendText(_ raw: String, style: Style, preservesWhitespace: Bool) {
            guard !raw.isEmpty, !isFull else { return }
            var text: String
            if preservesWhitespace {
                text = raw.replacing("\r\n", with: "\n").replacing("\r", with: "\n")
                // HTML 忽略紧跟在 <pre> 开始标签后的换行。
                if paragraph == nil, context.role == .preformatted, text.first == "\n" { text.removeFirst() }
            } else {
                text = ""
                var lastWasSpace = endsWithWhitespace
                for scalar in raw.unicodeScalars {
                    if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0C}" {
                        if !lastWasSpace { text.append(" ") }
                        lastWasSpace = true
                    } else {
                        text.unicodeScalars.append(scalar)
                        lastWasSpace = false
                    }
                }
            }
            guard !text.isEmpty else { return }
            let hasTrailingSpace = !preservesWhitespace && text.last == " "
            var counted = hasTrailingSpace ? String(text.dropLast()) : text
            if !counted.isEmpty {
                let leadingSpace = uncountedSpace ? 1 : 0
                let remaining = limit - count - leadingSpace
                guard remaining > 0 else {
                    count = limit
                    return
                }
                if counted.count > remaining {
                    counted = String(counted.prefix(remaining))
                    text = counted
                }
                count += leadingSpace + counted.count
                uncountedSpace = text.last == " "
            } else {
                uncountedSpace = true
            }
            ensureParagraph()
            if case .text(var previous, let previousStyle) = paragraph!.inlines.last, previousStyle == style {
                paragraph!.inlines.removeLast()
                previous += text
                paragraph!.inlines.append(.text(previous, style))
            } else {
                paragraph!.inlines.append(.text(text, style))
            }
        }

        private func appendImage(alt: String?) {
            guard !isFull else { return }
            count += uncountedSpace ? 2 : 1
            uncountedSpace = false
            ensureParagraph()
            let alt = alt?.trimmingCharacters(in: .whitespacesAndNewlines)
            paragraph!.inlines.append(.image(alt: alt?.isEmpty == false ? alt : nil))
        }

        func closeParagraph() {
            uncountedSpace = false
            guard var closing = paragraph else { return }
            paragraph = nil
            // 段尾的空格和换行不显示；<pre> 只去掉末尾的换行。
            let trimSpaces = closing.role != .preformatted
            while case .text(var text, let style) = closing.inlines.last {
                closing.inlines.removeLast()
                while let last = text.last, last == "\n" || (trimSpaces && last == " ") { text.removeLast() }
                if !text.isEmpty {
                    closing.inlines.append(.text(text, style))
                    break
                }
            }
            let hasContent = closing.inlines.contains {
                switch $0 {
                case .image: true
                case .text(let text, _): text.unicodeScalars.contains { !$0.properties.isWhitespace }
                }
            }
            guard hasContent else { return }
            blocks.append(.paragraph(closing))
        }
    }
}

// MARK: - 样式

extension HTMLRichText {
    fileprivate static func applyTagStyle(_ name: String, element: XMLElement, to style: inout Style) {
        switch name {
        case "b", "strong", "th": style.isBold = true
        case "i", "em", "cite", "var", "dfn", "address": style.isItalic = true
        case "u", "ins": style.isUnderlined = true
        case "s", "strike", "del": style.isStruckThrough = true
        case "code", "kbd", "samp", "tt", "pre", "listing", "xmp", "plaintext":
            // 浏览器给这些标签的默认字体是等宽字体，不继承外层的字体；标签自己的 `font-family` 随后仍会覆盖。
            style.isMonospaced = true
            style.fontFamily = nil
            if name == "code" || name == "kbd" || name == "samp" { style.isCode = true }
        case "small": style.fontSize /= 1.2
        case "big": style.fontSize *= 1.2
        case "sub", "sup":
            style.baseline = name == "sub" ? .subscript : .superscript
            style.fontSize /= 1.2
        case "span" where element.attribute(markAttribute) != nil:
            style.backgroundColor = Color(red: 1, green: 1, blue: 0)
        case "a":
            if let url = element.attribute("href").flatMap(link) { style.link = url }
        case "h1", "h2", "h3", "h4", "h5", "h6":
            style.isBold = true
            style.fontSize *= headingScales[(Int(String(name.last!)) ?? 1) - 1]
        case "font":
            if let color = element.attribute("color").flatMap(Color.init(css:)) { style.color = color }
            if let face = element.attribute("face")?.lowercased() {
                style.fontFamily = face
                style.isMonospaced = isMonospaceFamily(face)
            }
            if let size = element.attribute("size")?.trimmingCharacters(in: .whitespaces),
                let number = integer(size, in: -10...10)
            {
                let level = size.hasPrefix("+") || size.hasPrefix("-") ? 3 + number : number
                style.fontSize = fontTagSizes[min(max(level, 1), 7) - 1]
            }
        default:
            break
        }
    }

    fileprivate static func apply(_ css: [String: String], to style: inout Style, parentFontSize: Double) {
        for (property, value) in css {
            switch property {
            case "font-weight":
                if let weight = Int(value) {
                    style.isBold = weight >= 600
                } else if value == "bold" || value == "bolder" {
                    style.isBold = true
                } else if value == "normal" || value == "lighter" {
                    style.isBold = false
                }
            case "font-style":
                if value.hasPrefix("italic") || value.hasPrefix("oblique") {
                    style.isItalic = true
                } else if value == "normal" {
                    style.isItalic = false
                }
            case "text-decoration", "text-decoration-line":
                if value.contains("underline") { style.isUnderlined = true }
                if value.contains("line-through") { style.isStruckThrough = true }
            case "color":
                if let color = Color(css: value) { style.color = color }
            case "background-color", "background":
                if let color = Color(cssBackground: value) { style.backgroundColor = color.alpha > 0 ? color : nil }
            case "font-family":
                if value != "inherit", value != "initial" {
                    style.fontFamily = value
                    style.isMonospaced = isMonospaceFamily(value)
                }
            case "vertical-align":
                switch value {
                case "super":
                    if style.baseline == .normal { style.fontSize /= 1.2 }
                    style.baseline = .superscript
                case "sub":
                    if style.baseline == .normal { style.fontSize /= 1.2 }
                    style.baseline = .subscript
                case "baseline":
                    style.baseline = .normal
                default: break
                }
            default:
                break
            }
        }
        // 字号放在最后：`em` 和百分比相对父元素，标签自带的大小（如 <h1>）会被样式中的字号覆盖。
        if let value = css["font-size"], let size = fontSize(value, parent: parentFontSize) {
            style.fontSize = size
        }
    }

    fileprivate static func alignment(of element: XMLElement, css: [String: String]) -> Paragraph.Alignment? {
        let value = css["text-align"] ?? element.attribute("align")?.lowercased()
        switch value {
        case "center", "-webkit-center": return .center
        case "right", "end", "-webkit-right": return .right
        case "justify": return .justified
        case "left", "start", "-webkit-left": return .left
        default: return element.tagName == "center" ? .center : nil
        }
    }

    /// 解析 `style` 属性：属性名和值都转成小写，去掉 `!important`；后写的覆盖先写的。
    static func declarations(_ style: String?) -> [String: String] {
        guard let style, !style.isEmpty else { return [:] }
        var result: [String: String] = [:]
        func commit(_ declaration: Substring) {
            guard let colon = declaration.firstIndex(of: ":") else { return }
            let property = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var value = declaration[declaration.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value.hasSuffix("!important") {
                value = value.dropLast("!important".count).trimmingCharacters(in: .whitespaces)
            }
            guard !property.isEmpty, !value.isEmpty else { return }
            result[property] = value
        }
        var start = style.startIndex
        var depth = 0
        var quote: Character?
        for index in style.indices {
            let character = style[index]
            if let activeQuote = quote {
                if character == activeQuote { quote = nil }
                continue
            }
            switch character {
            case "\"", "'": quote = character
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case ";" where depth == 0:
                commit(style[start..<index])
                start = style.index(after: index)
            default: break
            }
        }
        commit(style[start...])
        return result
    }

    private static let fontSizeKeywords: [String: Double] = [
        "xx-small": 9, "x-small": 10, "small": 13, "medium": 16, "large": 18, "x-large": 24, "xx-large": 32,
        "xxx-large": 48,
    ]

    /// CSS 字号，结果为 px。不认识的写法（如 `calc()`、`var()`）返回 nil，沿用父元素的字号。
    static func fontSize(_ value: String, parent: Double) -> Double? {
        if let size = fontSizeKeywords[value] { return size }
        if value == "smaller" { return parent / 1.2 }
        if value == "larger" { return parent * 1.2 }
        let numberText: Substring
        let converted: (Double) -> Double
        if value.hasSuffix("rem") {
            numberText = value.dropLast(3)
            converted = { $0 * defaultFontSize }
        } else if value.hasSuffix("px") {
            numberText = value.dropLast(2)
            converted = { $0 }
        } else if value.hasSuffix("pt") {
            numberText = value.dropLast(2)
            converted = { $0 * 4 / 3 }
        } else if value.hasSuffix("em") {
            numberText = value.dropLast(2)
            converted = { $0 * parent }
        } else if value.hasSuffix("%") {
            numberText = value.dropLast(1)
            converted = { $0 / 100 * parent }
        } else {
            return nil
        }
        guard let number = Double(numberText.trimmingCharacters(in: .whitespaces)) else { return nil }
        return min(max(converted(number), 1), 300)
    }

    /// `hidden` 属性、`display: none` 和 `visibility: hidden` 的元素不显示。
    fileprivate static func isHidden(_ element: XMLElement, css: [String: String]? = nil) -> Bool {
        guard element.attribute("hidden") == nil else { return true }
        let css = css ?? declarations(element.attribute("style"))
        return css["display"] == "none" || css["visibility"] == "hidden"
    }

    fileprivate static func cells(of row: XMLElement) -> [XMLElement] {
        row.elementChildren.filter { ($0.tagName == "td" || $0.tagName == "th") && !isHidden($0) }
    }

    /// 读取属性中的整数并限定在范围内；超出 `Int` 的数也按边界处理，不参与可能溢出的运算。
    static func integer(_ value: String?, in range: ClosedRange<Int>) -> Int? {
        guard var text = value?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let isNegative = text.hasPrefix("-")
        if text.hasPrefix("+") || isNegative { text.removeFirst() }
        guard !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber) else { return nil }
        guard let magnitude = Int(text) else { return isNegative ? range.lowerBound : range.upperBound }
        return min(max(isNegative ? -magnitude : magnitude, range.lowerBound), range.upperBound)
    }

    private static let fontFamilyTrimCharacters = CharacterSet(charactersIn: "\"' ").union(.whitespaces)
    private static let monospaceFamilyKeywords = [
        "mono", "courier", "consolas", "menlo", "monaco", "code", "inconsolata",
    ]
    private static let romanValues: [(Int, String)] = [
        (1_000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
        (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I"),
    ]

    /// 第一个字体是常见的等宽字体时按代码显示。
    static func isMonospaceFamily(_ value: String) -> Bool {
        guard
            let first = value.split(separator: ",").first?
                .trimmingCharacters(in: fontFamilyTrimCharacters)
        else { return false }
        return monospaceFamilyKeywords.contains { first.contains($0) }
    }

    /// D-13：只保留浏览器会打开的链接，不保留 `javascript:`、`file:` 和相对路径。
    static func link(_ href: String) -> URL? {
        guard let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines)),
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || scheme == "mailto"
        else { return nil }
        return url
    }

    fileprivate static func alphabetic(_ number: Int) -> String {
        guard number > 0 else { return "\(number)" }
        var number = number
        var result = ""
        while number > 0 {
            number -= 1
            result = String(UnicodeScalar(UInt8(65 + number % 26))) + result
            number /= 26
        }
        return result
    }

    fileprivate static func roman(_ number: Int) -> String {
        guard (1...3_999).contains(number) else { return "\(number)" }
        var number = number
        var result = ""
        for (value, symbol) in romanValues {
            while number >= value {
                result += symbol
                number -= value
            }
        }
        return result
    }
}

// MARK: - 颜色

extension HTMLRichText.Color {
    private static let named: [String: (Int, Int, Int)] = [
        "black": (0, 0, 0), "white": (255, 255, 255), "red": (255, 0, 0), "green": (0, 128, 0),
        "blue": (0, 0, 255), "yellow": (255, 255, 0), "orange": (255, 165, 0), "purple": (128, 0, 128),
        "gray": (128, 128, 128), "grey": (128, 128, 128), "silver": (192, 192, 192), "maroon": (128, 0, 0),
        "olive": (128, 128, 0), "lime": (0, 255, 0), "aqua": (0, 255, 255), "cyan": (0, 255, 255),
        "teal": (0, 128, 128), "navy": (0, 0, 128), "fuchsia": (255, 0, 255), "magenta": (255, 0, 255),
        "pink": (255, 192, 203), "brown": (165, 42, 42), "gold": (255, 215, 0), "darkgray": (169, 169, 169),
        "darkgrey": (169, 169, 169), "lightgray": (211, 211, 211), "lightgrey": (211, 211, 211),
        "dimgray": (105, 105, 105), "dimgrey": (105, 105, 105), "darkred": (139, 0, 0), "darkgreen": (0, 100, 0),
        "darkblue": (0, 0, 139), "darkorange": (255, 140, 0), "crimson": (220, 20, 60), "indigo": (75, 0, 130),
        "violet": (238, 130, 238), "coral": (255, 127, 80), "salmon": (250, 128, 114), "tomato": (255, 99, 71),
        "orangered": (255, 69, 0), "royalblue": (65, 105, 225), "dodgerblue": (30, 144, 255),
        "steelblue": (70, 130, 180), "skyblue": (135, 206, 235), "lightblue": (173, 216, 230),
        "deepskyblue": (0, 191, 255), "seagreen": (46, 139, 87), "forestgreen": (34, 139, 34),
        "limegreen": (50, 205, 50), "chocolate": (210, 105, 30), "sienna": (160, 82, 45), "tan": (210, 180, 140),
        "beige": (245, 245, 220), "ivory": (255, 255, 240), "khaki": (240, 230, 140), "lavender": (230, 230, 250),
        "plum": (221, 160, 221), "orchid": (218, 112, 214), "turquoise": (64, 224, 208),
        "slategray": (112, 128, 144), "slategrey": (112, 128, 144), "whitesmoke": (245, 245, 245),
        "gainsboro": (220, 220, 220), "lightyellow": (255, 255, 224), "lightgreen": (144, 238, 144),
        "darkviolet": (148, 0, 211), "firebrick": (178, 34, 34),
    ]

    /// `#rgb`、`#rrggbb`（可带透明度）、`rgb()`、`rgba()` 和常用的颜色名。
    public init?(css value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "transparent" {
            self.init(red: 0, green: 0, blue: 0, alpha: 0)
        } else if value.hasPrefix("#") {
            var digits = Array(value.dropFirst())
            if digits.count == 3 || digits.count == 4 { digits = digits.flatMap { [$0, $0] } }
            guard digits.count == 6 || digits.count == 8,
                let number = UInt64(String(digits), radix: 16)
            else { return nil }
            let hasAlpha = digits.count == 8
            let rgb = hasAlpha ? number >> 8 : number
            self.init(
                red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255,
                blue: Double(rgb & 0xFF) / 255, alpha: hasAlpha ? Double(number & 0xFF) / 255 : 1)
        } else if value.hasPrefix("rgb"), let open = value.firstIndex(of: "("), let close = value.lastIndex(of: ")"),
            open < close
        {
            let components = value[value.index(after: open)..<close]
                .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
            guard components.count == 3 || components.count == 4 else { return nil }
            func component(_ text: Substring, scale: Double) -> Double? {
                if text == "none" { return 0 }
                if text.hasSuffix("%") { return Double(text.dropLast()).map { $0 / 100 } }
                return Double(text).map { $0 / scale }
            }
            guard let red = component(components[0], scale: 255), let green = component(components[1], scale: 255),
                let blue = component(components[2], scale: 255)
            else { return nil }
            let alpha = components.count == 4 ? component(components[3], scale: 1) : 1
            guard let alpha else { return nil }
            func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
            self.init(red: clamp(red), green: clamp(green), blue: clamp(blue), alpha: clamp(alpha))
        } else if let (red, green, blue) = Self.named[value] {
            self.init(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
        } else {
            return nil
        }
    }

    /// `background` 简写中的颜色，如 `rgb(255, 255, 255) none repeat scroll`。
    init?(cssBackground value: String) {
        if let color = Self(css: value) {
            self = color
            return
        }
        if let start = value.range(of: "rgb"), let close = value[start.lowerBound...].firstIndex(of: ")"),
            let color = Self(css: String(value[start.lowerBound...close]))
        {
            self = color
            return
        }
        for token in value.split(separator: " ") {
            if let color = Self(css: String(token)) {
                self = color
                return
            }
        }
        return nil
    }
}

extension XMLElement {
    fileprivate var tagName: String { (localName ?? name ?? "").lowercased() }

    fileprivate var elementChildren: [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement } }

    /// 属性名不区分大小写。
    fileprivate func attribute(_ name: String) -> String? {
        attributes?.first { ($0.localName ?? $0.name ?? "").lowercased() == name }?.stringValue
    }
}
