import Foundation
import Testing

@testable import Core

/// CB-27、D-105：查看窗口中 HTML 富文本的结构和样式。
struct HTMLRichTextTests {
    private typealias Style = HTMLRichText.Style

    private func document(_ html: String, limit: Int = 20_000) throws -> HTMLRichText.Document {
        try #require(HTMLRichText.document(from: Data(html.utf8), limit: limit))
    }

    private func paragraphs(_ html: String, limit: Int = 20_000) throws -> [HTMLRichText.Paragraph] {
        try document(html, limit: limit).blocks.compactMap {
            if case .paragraph(let paragraph) = $0 { return paragraph }
            return nil
        }
    }

    /// 段落中每一段文字和它的样式。
    private func runs(_ paragraph: HTMLRichText.Paragraph) -> [(String, Style)] {
        paragraph.inlines.compactMap {
            if case .text(let text, let style) = $0 { return (text, style) }
            return nil
        }
    }

    // MARK: - 空白和段落

    @Test func collapsesWhitespaceLikeBrowsers() throws {
        let result = try paragraphs("<p>  Hello \n\t  <b>bold</b>   world  </p>\n<div>\n  Second\n</div>")
        #expect(result.map(\.text) == ["Hello bold world", "Second"])
        #expect(runs(result[0]).map(\.0) == ["Hello ", "bold", " world"])
    }

    @Test func lineBreaksStayInParagraph() throws {
        let result = try paragraphs("<p>One<br>Two<br></p><p>Three</p>")
        #expect(result.map(\.text) == ["One\nTwo", "Three"])
    }

    @Test func preformattedKeepsWhitespace() throws {
        let result = try paragraphs("<pre>\nfunc a() {\n\treturn  1\n}\n</pre><p>after</p>")
        #expect(result[0].role == .preformatted)
        #expect(result[0].text == "func a() {\n\treturn  1\n}")
        #expect(runs(result[0]).allSatisfy { $0.1.isMonospaced })
        #expect(result[1].text == "after")
    }

    @Test func whiteSpacePreWrapKeepsSpaces() throws {
        let result = try paragraphs(
            "<p><span style=\"white-space: pre-wrap\">a   b\nc</span>  d\n e</p><p>x\ty</p>")
        #expect(result.map(\.text) == ["a   b\nc d e", "x y"])
    }

    /// 系统的 tidy 不认识 HTML5 元素，预处理后仍要分段。
    @Test func html5BlocksStaySeparate() throws {
        let html =
            "<section>One</section><article><header>Two</header><figure>Three<figcaption>Four</figcaption></figure></article>"
        #expect(try paragraphs(html).map(\.text) == ["One", "Two", "Three", "Four"])
    }

    @Test func skipsHiddenAndNonVisualElements() throws {
        let html = """
            <head><title>T</title><style>p { color: red }</style></head>
            <body><script>alert(1)</script><p>Shown</p><p style="display: none">Hidden</p>
            <p hidden>Also hidden</p><noscript>No</noscript></body>
            """
        #expect(try paragraphs(html).map(\.text) == ["Shown"])
    }

    @Test func dropsEmptyParagraphs() throws {
        let result = try paragraphs("<p>&nbsp;</p><p> </p><div><br></div><p>Text</p>")
        #expect(result.map(\.text) == ["Text"])
    }

    @Test func inlineDisplayKeepsDivsOnOneLine() throws {
        let html = "<div style=\"display: inline\">A</div> <div style=\"display:inline !important\">B</div>"
        #expect(try paragraphs(html).map(\.text) == ["A B"])
    }

    @Test func stopsAtLimit() throws {
        let result = try paragraphs("<p>abcdef</p><p>ghijkl</p><p>mnop</p>", limit: 8)
        #expect(result.map(\.text) == ["abcdef", "gh"])
    }

    @Test func returnsNilWithoutVisibleContent() {
        #expect(HTMLRichText.document(from: Data("<script>x</script>".utf8), limit: 100) == nil)
        #expect(HTMLRichText.document(from: Data("<p>x</p>".utf8), limit: 0) == nil)
    }

    // MARK: - 文字样式

    @Test func inlineStylesFromTags() throws {
        let html = "<p><b>B</b><i>I</i><u>U</u><s>S</s><code>C</code><sup>2</sup><mark>M</mark></p>"
        let styles = Dictionary(uniqueKeysWithValues: try runs(paragraphs(html)[0]).map { ($0.0, $0.1) })
        #expect(styles["B"]?.isBold == true)
        #expect(styles["I"]?.isItalic == true)
        #expect(styles["U"]?.isUnderlined == true)
        #expect(styles["S"]?.isStruckThrough == true)
        #expect(styles["C"]?.isMonospaced == true)
        #expect(styles["2"]?.baseline == .superscript)
        #expect(styles["2"]?.fontSize ?? 0 < HTMLRichText.defaultFontSize)
        #expect(styles["M"]?.backgroundColor == HTMLRichText.Color(red: 1, green: 1, blue: 0))
    }

    /// Google 文档复制的内容整段包在 `<b style="font-weight:normal">` 中，不能整段变粗。
    @Test func styleAttributeOverridesTag() throws {
        let html = """
            <b style="font-weight:normal;" id="docs-internal-guid-1"><p><span style="font-size:11pt;\
            font-weight:400;color:#000000">Plain</span><span style="font-weight:700">Bold</span></p></b>
            """
        let result = try runs(paragraphs(html)[0])
        #expect(result.map(\.0) == ["Plain", "Bold"])
        #expect(result[0].1.isBold == false)
        #expect(result[1].1.isBold == true)
        #expect(abs(result[0].1.fontSize - 11 * 4 / 3) < 0.01)
        #expect(result[0].1.color == HTMLRichText.Color(red: 0, green: 0, blue: 0))
    }

    @Test func cssTextStyles() throws {
        let html = """
            <p><span style="font-style: italic; text-decoration: underline line-through; \
            background: rgb(255, 0, 0) none repeat; font-family: Menlo, monospace">X</span></p>
            """
        let style = try #require(try runs(paragraphs(html)[0]).first?.1)
        #expect(style.isItalic && style.isUnderlined && style.isStruckThrough && style.isMonospaced)
        #expect(style.backgroundColor == HTMLRichText.Color(red: 1, green: 0, blue: 0))
    }

    @Test func headingsAreBoldAndLarger() throws {
        let result = try paragraphs("<h1>Title</h1><h3 style=\"font-size: 20px\">Sub</h3><p>Body</p>")
        #expect(result.map(\.role) == [.heading(1), .heading(3), .body])
        #expect(runs(result[0])[0].1.isBold)
        #expect(runs(result[0])[0].1.fontSize == 32)
        #expect(runs(result[1])[0].1.fontSize == 20)
        #expect(runs(result[2])[0].1.fontSize == 16)
    }

    @Test func fontSizesAreRelativeToParent() throws {
        let html = """
            <div style="font-size: 20px"><span style="font-size: 1.5em">A</span>\
            <span style="font-size: 50%">B</span><small>C</small><font size="5">D</font></div>
            """
        let sizes = try runs(paragraphs(html)[0]).map(\.1.fontSize)
        #expect(sizes == [30, 10, 20 / 1.2, 24])
    }

    @Test func dominantFontSizeCountsCharacters() throws {
        let html = "<h1>Hi</h1><p style=\"font-size: 14px\">A longer body paragraph</p>"
        #expect(try document(html).dominantFontSize == 14)
    }

    @Test func keepsOnlyBrowsableLinks() throws {
        let html = """
            <p><a href="https://example.com/a?b=1">web</a> <a href="javascript:alert(1)">js</a> \
            <a href="file:///etc/hosts">file</a> <a href="/relative">rel</a> <a href="mailto:a@b.c">mail</a></p>
            """
        let links = try runs(paragraphs(html)[0]).filter { $0.1.link != nil }
        #expect(links.map(\.0) == ["web", "mail"])
        #expect(links.map(\.1.link) == [URL(string: "https://example.com/a?b=1"), URL(string: "mailto:a@b.c")])
    }

    @Test func imagesLeaveOnlyAPlaceholder() throws {
        let paragraph = try paragraphs("<p>Before <img src=\"https://example.com/a.png\" alt=\" Logo \"> after</p>")[0]
        #expect(paragraph.inlines.contains(.image(alt: "Logo")))
        #expect(paragraph.text == "Before \u{FFFC} after")
    }

    // MARK: - 列表和引用

    @Test func listsHaveMarkersAndLevels() throws {
        let html = """
            <ul><li>One<ul><li>Nested</li></ul></li><li><p>Two</p><p>More</p></li></ul>
            <ol start="3"><li>Three</li><li value="7">Seven</li><li>Eight</li></ol>
            <ol type="a"><li>a</li><li>b</li></ol><ul style="list-style-type: none"><li>Bare</li></ul>
            """
        let result = try paragraphs(html)
        #expect(result.map(\.text) == ["One", "Nested", "Two", "More", "Three", "Seven", "Eight", "a", "b", "Bare"])
        #expect(result.map(\.listMarker) == ["•", "◦", "•", nil, "3.", "7.", "8.", "a.", "b.", nil])
        #expect(result.map(\.listLevel) == [1, 2, 1, 1, 1, 1, 1, 1, 1, 1])
    }

    @Test func blockquotesNest() throws {
        let result = try paragraphs("<blockquote><p>Outer</p><blockquote>Inner</blockquote></blockquote><p>Out</p>")
        #expect(result.map(\.quoteLevel) == [1, 2, 0])
    }

    @Test func alignmentFromStyleAndAttributes() throws {
        let result = try paragraphs(
            "<p style=\"text-align: center\">C</p><div align=\"right\">R</div><center>M</center><p>L</p>")
        #expect(result.map(\.alignment) == [.center, .right, .center, nil])
    }

    // MARK: - 表格

    @Test func tablesKeepCellsAndSpans() throws {
        let html = """
            <p>Before</p>
            <table><thead><tr><th>Name</th><th>Value</th><th>Note</th></tr></thead>
            <tbody><tr><td rowspan="2">A</td><td colspan="2" style="background-color: #eeeeee">wide</td></tr>
            <tr><td>2</td><td><p>x</p><p>y</p></td></tr></tbody></table>
            <p>After</p>
            """
        let blocks = try document(html).blocks
        #expect(blocks.count == 3)
        guard case .table(let table) = blocks[1] else {
            Issue.record("第二块应是表格")
            return
        }
        #expect(table.columnCount == 3)
        let layout = table.cells.map { "\($0.row),\($0.column) \($0.rowSpan)x\($0.columnSpan)" }
        #expect(layout == ["0,0 1x1", "0,1 1x1", "0,2 1x1", "1,0 2x1", "1,1 1x2", "2,1 1x1", "2,2 1x1"])
        #expect(table.cells[0].isHeader && table.cells[0].paragraphs[0].alignment == .center)
        #expect(runs(table.cells[0].paragraphs[0])[0].1.isBold)
        #expect(
            table.cells[4].backgroundColor == HTMLRichText.Color(red: 0xEE / 255, green: 0xEE / 255, blue: 0xEE / 255))
        #expect(runs(table.cells[4].paragraphs[0])[0].1.backgroundColor == nil)
        #expect(table.cells[6].paragraphs.map(\.text) == ["x", "y"])
    }

    @Test func nestedTablesBecomeParagraphs() throws {
        let html = "<table><tr><td><table><tr><td>In1</td><td>In2</td></tr></table></td></tr></table>"
        guard case .table(let table) = try document(html).blocks.first else {
            Issue.record("应是表格")
            return
        }
        #expect(table.cells.count == 1)
        #expect(table.cells[0].paragraphs.map(\.text) == ["In1", "In2"])
    }

    // MARK: - CSS 解析

    @Test(arguments: [
        ("#fff", HTMLRichText.Color(red: 1, green: 1, blue: 1)),
        ("#00FF0080", HTMLRichText.Color(red: 0, green: 1, blue: 0, alpha: 128.0 / 255)),
        ("rgb(255, 0, 0)", HTMLRichText.Color(red: 1, green: 0, blue: 0)),
        ("rgba(0, 0, 255, 0.5)", HTMLRichText.Color(red: 0, green: 0, blue: 1, alpha: 0.5)),
        ("rgb(0 0 0 / 50%)", HTMLRichText.Color(red: 0, green: 0, blue: 0, alpha: 0.5)),
        ("Navy", HTMLRichText.Color(red: 0, green: 0, blue: 128.0 / 255)),
        ("transparent", HTMLRichText.Color(red: 0, green: 0, blue: 0, alpha: 0)),
    ])
    func parsesColors(_ value: String, _ expected: HTMLRichText.Color) {
        #expect(HTMLRichText.Color(css: value) == expected)
    }

    @Test(arguments: ["var(--fg)", "inherit", "#12", "rgb(1, 2)", "hsl(0, 0%, 0%)"])
    func ignoresUnsupportedColors(_ value: String) {
        #expect(HTMLRichText.Color(css: value) == nil)
    }

    @Test func parsesDeclarations() {
        let css = HTMLRichText.declarations(
            "Color: RED; font-family: \"A;B\", serif; background: url(a;b.png) #fff; display: inline !important;")
        #expect(css["color"] == "red")
        #expect(css["font-family"] == "\"a;b\", serif")
        #expect(css["background"] == "url(a;b.png) #fff")
        #expect(css["display"] == "inline")
    }

    // MARK: - 审查意见（PR #88）

    /// 列表编号和 `<font size>` 中极大的数不能让整数溢出。
    @Test func hugeNumbersDoNotOverflow() throws {
        let html = """
            <ol start="9223372036854775807"><li>a</li><li>b</li></ol>
            <ol><li value="99999999999999999999">c</li></ol><ol start="-9223372036854775808"><li>d</li></ol>
            <p><font size="+9223372036854775807">e</font></p>
            """
        let result = try paragraphs(html)
        #expect(result.map(\.listMarker) == ["1000000.", "1000000.", "1000000.", "-1000000.", nil])
        #expect(runs(result[4])[0].1.fontSize == 48)
    }

    @Test func boundedIntegers() {
        #expect(HTMLRichText.integer(" 12 ", in: 1...100) == 12)
        #expect(HTMLRichText.integer("+3", in: -10...10) == 3)
        #expect(HTMLRichText.integer("-3", in: -10...10) == -3)
        #expect(HTMLRichText.integer("99999999999999999999", in: 1...100) == 100)
        #expect(HTMLRichText.integer("-99999999999999999999", in: 1...100) == 1)
        #expect(HTMLRichText.integer("1e3", in: 1...100) == nil)
        #expect(HTMLRichText.integer("٣", in: 1...100) == nil)
        #expect(HTMLRichText.integer(nil, in: 1...100) == nil)
    }

    /// 超过 64 列的表格改为文字，第 65 列起的内容不能丢。
    @Test func wideTablesFallBackToText() throws {
        let cells = (1...65).map { "<td>c\($0)</td>" }.joined()
        let blocks = try document("<table><tr>\(cells)</tr><tr><td>next</td></tr></table>").blocks
        #expect(!blocks.contains { if case .table = $0 { true } else { false } })
        let texts = blocks.compactMap { block -> String? in
            if case .paragraph(let paragraph) = block { return paragraph.text }
            return nil
        }
        #expect(texts == [(1...65).map { "c\($0)" }.joined(separator: "\t"), "next"])
    }

    /// 回退成文字的宽表每个字符只计一次字数：低于上限时整行完整显示。
    @Test func wideTableTextIsCountedOnce() throws {
        // 每格 180 个字：176 个 w 加上 4 位编号，最后一格以 0065 结尾。
        let texts = (1...65).map { number -> String in
            let id = String(number)
            return String(repeating: "w", count: 176) + String(repeating: "0", count: 4 - id.count) + id
        }
        let result = try paragraphs("<table><tr>\(texts.map { "<td>\($0)</td>" }.joined())</tr></table>")
        let expected = texts.joined(separator: "\t")
        #expect(expected.count == 11_764)
        #expect(result.map(\.text) == [expected])
    }

    @Test func largeTablesFallBackToText() throws {
        let rows = String(repeating: "<tr><td>a</td><td></td></tr>", count: 1_001)
        let blocks = try document("<table>\(rows)</table>").blocks
        #expect(!blocks.contains { if case .table = $0 { true } else { false } })
        #expect(blocks.count == 1_001)
    }

    /// 网页上隐藏的行、单元格和表格分组不显示，也不占行列位置。
    @Test func hiddenRowsAndCellsAreSkipped() throws {
        let html = """
            <table><tr><td>A</td><td style="display: none">hidden cell</td><td>B</td></tr>
            <tr hidden><td>hidden row</td></tr><tr style="display:none"><td>styled row</td></tr>
            <tbody style="visibility: hidden"><tr><td>hidden body</td></tr></tbody>
            <tr><td>C</td><td hidden>x</td></tr></table>
            """
        guard case .table(let table) = try document(html).blocks.first else {
            Issue.record("应是表格")
            return
        }
        #expect(table.cells.map { $0.paragraphs.map(\.text).joined() } == ["A", "B", "C"])
        #expect(table.cells.map { "\($0.row),\($0.column)" } == ["0,0", "0,1", "1,0"])
        #expect(table.columnCount == 2)
    }

    @Test func keepsFontFamilies() throws {
        let html = """
            <p style="font-family: Georgia, 'Times New Roman', serif">G</p>\
            <p><font face="Helvetica">H</font></p><p style="font-family: Menlo, monospace">M</p>
            """
        let styles = try paragraphs(html).map { runs($0)[0].1 }
        #expect(styles.map(\.fontFamily) == ["georgia, 'times new roman', serif", "helvetica", "menlo, monospace"])
        #expect(styles.map(\.isMonospaced) == [false, false, true])
    }

    /// `code`、`pre` 不继承外层的字体，默认用等宽字体；自己写了字体时以自己的为准。
    @Test func codeDoesNotInheritBodyFont() throws {
        let html = """
            <div style="font-family: Georgia"><p>Body</p><p><code>inline</code></p><pre>block</pre>\
            <p><code style="font-family: Courier">custom</code></p></div>
            """
        let styles = try paragraphs(html).map { runs($0)[0].1 }
        #expect(styles.map(\.fontFamily) == ["georgia", nil, nil, "courier"])
        #expect(styles.map(\.isMonospaced) == [false, true, true, true])
    }

    /// 行内代码由 App 加灰底：`code`、`kbd`、`samp` 和其中的文字算代码，只换了等宽字体的不算。
    @Test func marksCodeElements() throws {
        let html = """
            <p>Run <code>make <b>all</b></code>, press <kbd>⌘C</kbd>, see <samp>ok</samp>, \
            <tt>tt</tt> and <span style="font-family: monospace">mono</span>.</p><pre><code>block</code></pre>
            """
        let result = try paragraphs(html)
        let styles = Dictionary(runs(result[0]).map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
        #expect(["make ", "all", "⌘C", "ok"].allSatisfy { styles[$0]?.isCode == true })
        #expect(["Run ", "tt", "mono"].allSatisfy { styles[$0]?.isCode == false })
        #expect(styles["mono"]?.isMonospaced == true)
        // `<pre>` 中的 `<code>` 同样标记，是否加灰底由 App 按段落是否为代码块决定。
        #expect(result[1].role == .preformatted && runs(result[1]).allSatisfy { $0.1.isCode })
    }

    /// 同名标签嵌套时，关闭内层标签不能结束外层的保留空白。
    @Test func nestedSameNamePreWrapKeepsSpaces() throws {
        let html = """
            <p><span style="white-space: pre-wrap"><span>A</span>   <span>B</span></span></p>\
            <div style="white-space: pre-wrap"><div>C</div>  <div>D</div></div><p><span>E</span>   <span>F</span></p>
            """
        #expect(try paragraphs(html).map(\.text) == ["A   B", "C", "D", "E F"])
    }

    /// `pre-wrap` 中两个标签之间只有空格的片段也要保留；表格中的排版空白不受影响。
    @Test func preWrapKeepsSpacesBetweenTags() throws {
        let html = """
            <p style="white-space: pre-wrap"><span>a</span>   <span>b</span></p>
            <p><span>c</span>   <span>d</span></p>
            <table>
              <tr>
                <td>x</td>
              </tr>
            </table>
            """
        let blocks = try document(html).blocks
        let texts = blocks.compactMap { block -> String? in
            if case .paragraph(let paragraph) = block { return paragraph.text }
            return nil
        }
        #expect(texts == ["a   b", "c d"])
        #expect(blocks.count == 3)
    }

    @Test func parsesFontSizes() {
        #expect(HTMLRichText.fontSize("12pt", parent: 16) == 16)
        #expect(HTMLRichText.fontSize("2rem", parent: 10) == 32)
        #expect(HTMLRichText.fontSize("large", parent: 10) == 18)
        #expect(HTMLRichText.fontSize("calc(1em + 2px)", parent: 16) == nil)
    }
}
