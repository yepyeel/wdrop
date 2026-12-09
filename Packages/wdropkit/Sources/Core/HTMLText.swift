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
        guard html.utf8.contains(where: { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) else { return html }
        // 按 UnicodeScalar 视图直接索引扫描，避免分配整份 [UnicodeScalar] 数组，同时不把 CRLF 合并为单个 Character。
        let scalars = html.unicodeScalars
        let endIndex = scalars.endIndex
        var output = ""
        output.reserveCapacity(html.utf8.count)
        var index = scalars.startIndex
        var preDepth = 0

        @inline(__always)
        func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
            (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z")
        }

        @inline(__always)
        func isTagStart(at pos: String.UnicodeScalarView.Index) -> Bool {
            let nextPos = scalars.index(after: pos)
            guard nextPos < endIndex else { return false }
            let next = scalars[nextPos]
            return isASCIILetter(next) || next == "/" || next == "!" || next == "?"
        }

        @inline(__always)
        func isPreTagName(from start: String.UnicodeScalarView.Index, to end: String.UnicodeScalarView.Index) -> Bool {
            guard start < end else { return false }
            let p = scalars[start].value | 0x20
            guard p == 0x70 else { return false }
            let i1 = scalars.index(after: start)
            guard i1 < end, (scalars[i1].value | 0x20) == 0x72 else { return false }
            let i2 = scalars.index(after: i1)
            guard i2 < end, (scalars[i2].value | 0x20) == 0x65 else { return false }
            return scalars.index(after: i2) == end
        }

        var copyStart = index
        while index < endIndex {
            if scalars[index] == "<" && isTagStart(at: index) {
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
                            index = end
                            continue
                        }
                    }
                }
                var end = p1
                var quote: UnicodeScalar?
                var prevScalar: UnicodeScalar = "<"
                var closedWithGreater = false
                while end < endIndex {
                    let scalar = scalars[end]
                    if let activeQuote = quote {
                        if scalar == activeQuote { quote = nil }
                    } else if scalar == "\"" || scalar == "'" {
                        quote = scalar
                    } else if scalar == ">" {
                        end = scalars.index(after: end)
                        closedWithGreater = true
                        break
                    }
                    prevScalar = scalar
                    end = scalars.index(after: end)
                }
                let isClosing = p1 < end && scalars[p1] == "/"
                let nameStart = isClosing ? scalars.index(after: p1) : p1
                var nameEnd = nameStart
                while nameEnd < end, isASCIILetter(scalars[nameEnd]) {
                    nameEnd = scalars.index(after: nameEnd)
                }
                if isPreTagName(from: nameStart, to: nameEnd) {
                    if isClosing {
                        preDepth = max(0, preDepth - 1)
                    } else if !(closedWithGreater && prevScalar == "/") {
                        preDepth += 1
                    }
                }
                index = end
                continue
            }
            let scalar = scalars[index]
            let replacement: StaticString? =
                if scalar == "\t" {
                    "&#9;"
                } else if preDepth > 0 && scalar == "\n" {
                    "&#10;"
                } else if preDepth > 0 && scalar == "\r" {
                    "&#13;"
                } else {
                    nil
                }
            if let replacement {
                if copyStart < index {
                    output.append(contentsOf: html[copyStart..<index])
                }
                output.append("\(replacement)")
                index = scalars.index(after: index)
                copyStart = index
            } else {
                index = scalars.index(after: index)
            }
        }
        if copyStart < endIndex {
            output.append(contentsOf: html[copyStart..<endIndex])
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
