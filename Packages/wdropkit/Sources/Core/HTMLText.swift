import Foundation

/// CB-02、CB-22：从 HTML 提取用于搜索和纯文本粘贴的文字；也用于 HTML 文件的正文摘录（PRD-03 §5.2）。
/// D-13：只解析本地文档树，不使用会加载图片、样式表的网页渲染器，也不读取外部实体。
public enum HTMLText {
    private static let ignoredElements: Set<String> = ["head", "script", "style", "template"]
    private static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "dd", "div", "dl", "dt", "fieldset", "figcaption", "figure",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav", "ol", "p", "pre",
        "section", "table", "tr", "ul",
    ]

    public static func plainText(from data: Data) -> String? {
        rawPlainText(from: data)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 保留 `<pre>` 等预格式化文本的首尾空格、缩进、换行与制表符，供剪贴板采集、独立查看与全文复制使用（D-13：仍只解析本地文档树）。
    public static func rawPlainText(from data: Data) -> String? {
        guard let html = decode(data),
            // libtidy 会展开文本中的 \t、并吞掉 <pre> 中注释后的换行；先在解析前转为数字字符实体加以保护。
            let document = try? XMLDocument(
                xmlString: protectPreformattedWhitespace(html),
                options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]),
            let root = document.rootElement()
        else { return nil }
        var text = ""
        var pendingBreak = false
        append(root, to: &text, pendingBreak: &pendingBreak, inPre: false)
        return text
    }

    private static func protectPreformattedWhitespace(_ html: String) -> String {
        guard html.unicodeScalars.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) else { return html }
        // 按 UnicodeScalar 扫描，避免 Swift 将 CRLF ("\r\n") 合并为单个 Character，同时安全处理截断标签。
        let scalars = Array(html.unicodeScalars)
        var output = ""
        output.reserveCapacity(html.count)
        var index = 0
        var preDepth = 0

        func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
            (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z")
        }

        func isTagStart(at pos: Int) -> Bool {
            guard pos + 1 < scalars.count else { return false }
            let next = scalars[pos + 1]
            return isASCIILetter(next) || next == "/" || next == "!" || next == "?"
        }

        while index < scalars.count {
            if scalars[index] == "<" && isTagStart(at: index) {
                if index + 3 < scalars.count && scalars[index + 1] == "!" && scalars[index + 2] == "-"
                    && scalars[index + 3] == "-"
                {
                    var end = index + 4
                    while end + 2 < scalars.count
                        && !(scalars[end] == "-" && scalars[end + 1] == "-" && scalars[end + 2] == ">")
                    {
                        end += 1
                    }
                    let nextIndex = min(scalars.count, end + 3)
                    output.unicodeScalars.append(contentsOf: scalars[index..<nextIndex])
                    index = nextIndex
                    continue
                }
                var end = index + 1
                var quote: UnicodeScalar?
                while end < scalars.count {
                    let scalar = scalars[end]
                    if let activeQuote = quote {
                        if scalar == activeQuote { quote = nil }
                    } else if scalar == "\"" || scalar == "'" {
                        quote = scalar
                    } else if scalar == ">" {
                        end += 1
                        break
                    }
                    end += 1
                }
                let isClosing = index + 1 < end && scalars[index + 1] == "/"
                let nameStart = index + (isClosing ? 2 : 1)
                var nameEnd = nameStart
                while nameEnd < end, isASCIILetter(scalars[nameEnd]) {
                    nameEnd += 1
                }
                if nameEnd > nameStart,
                    String(String.UnicodeScalarView(scalars[nameStart..<nameEnd])).lowercased() == "pre"
                {
                    if isClosing {
                        preDepth = max(0, preDepth - 1)
                    } else if !(end >= index + 2 && scalars[end - 2] == "/" && scalars[end - 1] == ">") {
                        preDepth += 1
                    }
                }
                output.unicodeScalars.append(contentsOf: scalars[index..<end])
                index = end
                continue
            }
            let scalar = scalars[index]
            if scalar == "\t" {
                output.append("&#9;")
            } else if preDepth > 0 && scalar == "\n" {
                output.append("&#10;")
            } else if preDepth > 0 && scalar == "\r" {
                output.append("&#13;")
            } else {
                output.unicodeScalars.append(scalar)
            }
            index += 1
        }
        return output
    }

    static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        var text: NSString?
        NSString.stringEncoding(
            for: data, encodingOptions: [.allowLossyKey: false], convertedString: &text, usedLossyConversion: nil)
        return text as String?
    }

    private static func isHTMLInterTagWhitespace(_ scalar: UnicodeScalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0C}"
    }

    private static func append(_ node: XMLNode, to text: inout String, pendingBreak: inout Bool, inPre: Bool) {
        if node.kind == .text {
            let value = node.stringValue ?? ""
            guard !value.isEmpty else { return }
            // documentTidyHTML 会在块级标签或单元格外插入纯 ASCII 排版空白；显式 &nbsp; (U+00A0) 属于有效内容不能跳过。
            if !inPre, text.isEmpty || pendingBreak, value.unicodeScalars.allSatisfy(isHTMLInterTagWhitespace) {
                return
            }
            if pendingBreak, !text.isEmpty, text.last != "\n" {
                text += "\n"
            }
            pendingBreak = false
            text += value
            return
        }
        guard node.kind == .element else { return }
        let name = (node.localName ?? node.name ?? "").lowercased()
        guard !ignoredElements.contains(name) else { return }
        if name == "br" {
            pendingBreak = false
            text += "\n"
            return
        }
        let isBlock = blockElements.contains(name)
        let childInPre = inPre || name == "pre"
        if isBlock, !text.isEmpty {
            pendingBreak = true
        }
        var lastChildWroteText = false
        if name == "tr" {
            // 每个单元格独立收集自身正文与局部换行，防止空块级元素（如 <td><p></p></td>）把同一行拆成两行。
            var cellIndex = 0
            var flushedRowBreak = false
            for child in node.children ?? [] {
                let childName = (child.localName ?? child.name ?? "").lowercased()
                if child.kind == .element && (childName == "td" || childName == "th") {
                    var cellText = ""
                    var cellBreak = false
                    append(child, to: &cellText, pendingBreak: &cellBreak, inPre: childInPre)
                    if cellIndex > 0 || !cellText.isEmpty {
                        if !flushedRowBreak, pendingBreak, !text.isEmpty, text.last != "\n" {
                            text += "\n"
                        }
                        flushedRowBreak = true
                        pendingBreak = false
                    }
                    if cellIndex > 0 {
                        text += "\t"
                    }
                    text += cellText
                    cellIndex += 1
                    lastChildWroteText = false
                } else {
                    let countBefore = text.utf8.count
                    append(child, to: &text, pendingBreak: &pendingBreak, inPre: childInPre)
                    lastChildWroteText = child.kind == .text && text.utf8.count > countBefore
                }
            }
        } else {
            for child in node.children ?? [] {
                let countBefore = text.utf8.count
                append(child, to: &text, pendingBreak: &pendingBreak, inPre: childInPre)
                lastChildWroteText = child.kind == .text && text.utf8.count > countBefore
            }
        }
        // Foundation 的 documentTidyHTML 会在块级元素末尾补合成换行、在 <td>/<th> 末尾补合成空格或换行；
        // 仅当末尾文本节点确实写入了内容时才剥离这一个合成字符，避免误删显式 <br> 产生的换行。
        if isBlock, !inPre, lastChildWroteText, text.unicodeScalars.last == "\n" {
            text.unicodeScalars.removeLast()
        }
        if name == "td" || name == "th", !inPre, lastChildWroteText,
            text.unicodeScalars.last == " " || text.unicodeScalars.last == "\n"
        {
            text.unicodeScalars.removeLast()
        }
        if isBlock, !text.isEmpty {
            pendingBreak = true
        }
    }
}
