import AppKit
import Core
import GRDB
import Storage
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// CB-27、D-105：查看窗口按原格式显示富文本。只用内存数据库和屏幕外的窗口，不读写系统剪贴板，不切换前台 App。
@main
enum RichTextPreviewTests {
    private static var checks = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            do {
                try await verifyHTMLStructure()
                try await verifyRTFDImages()
                try await verifyFolderAttachment()
                try await verifyMultipleSegments()
                try await verifyCellBackgroundKeepsTextColor()
                try await verifyFontFamilies()
                try await verifyRTFScaling()
                try await verifyOversizedHTML()
                try await verifyRendering(dark: false)
                try await verifyRendering(dark: true)
                try await verifyCodeStaysHighlighted()
                verifyCopyLabelKeepsSize()
                try await verifyEditedDocument()
                try await verifyLateDocumentDoesNotOverwrite()
                print("PASS: \(checks) rich text preview regressions")
                app.terminate(nil)
            } catch {
                fail("富文本查看测试失败：\(error)")
            }
        }
        app.run()
    }

    static let html = """
        <meta charset='utf-8'><h1 style="color: rgb(0, 0, 0)">Rich Title</h1>
        <p style="font-size: 14px; color: rgb(32, 33, 36); background-color: rgb(255, 255, 255)">Body with \
        <b>bold</b>, <code>git status</code>, <i>italic</i>, <a href="https://example.com/page">example link</a>, \
        <a href="javascript:alert(1)">script link</a> and <span style="color: #c00">red words</span>.\
        <img src="https://example.com/remote.png" alt="remote"></p>
        <ul style="font-size: 14px"><li>First point</li><li>Second point</li></ul>
        <table style="font-size: 14px"><tr><th>Name</th><th>Score</th></tr><tr><td>Alpha</td><td>42</td></tr></table>
        <blockquote style="font-size: 14px">Quoted words</blockquote><hr>
        <ol style="font-size: 14px"><li>Ordered one</li><li>Ordered two</li></ol>
        <pre>Preformatted   notes
          keep spaces</pre>
        """

    private static func makeLoader() throws -> (PreviewLoader, AppDatabase, URL) {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-rich-preview-\(UUID())")
        let loader = PreviewLoader(
            library: Library(database: database, store: ContentStore(paths: AppPaths(root: root))))
        return (loader, database, root)
    }

    private static func insertRichText(
        _ database: AppDatabase, text: String, formats: [(UTType, Data)]
    ) throws -> Item {
        var representations = formats.map { Representation.Content(itemIndex: 0, type: $0.0.identifier, data: $0.1) }
        representations.append(.init(itemIndex: 0, type: UTType.utf8PlainText.identifier, data: Data(text.utf8)))
        return try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Rich", searchText: text), representations: representations)
    }

    // MARK: - 结构

    private static func verifyHTMLStructure() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try insertRichText(database, text: "Rich Title", formats: [(.html, Data(html.utf8))])
        guard let document = await loader.richDocument(for: item, limit: 20_000) else { fail("HTML 应排版为富文本") }
        let string = document.string as NSString

        func attribute(_ key: NSAttributedString.Key, of text: String) -> Any? {
            let range = string.range(of: text)
            expect(range.location != NSNotFound, "排版结果中应有「\(text)」")
            return document.attribute(key, at: range.location, effectiveRange: nil)
        }
        let bodyFont = attribute(.font, of: "Body with") as? NSFont
        let titleFont = attribute(.font, of: "Rich Title") as? NSFont
        expect(bodyFont?.pointSize == RichTextDocument.bodySize, "正文缩放到 15 pt")
        expect((titleFont?.pointSize ?? 0) > 25, "标题保持相对大小")
        expect(
            (attribute(.font, of: "bold") as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true, "粗体保留")
        expect(
            (attribute(.font, of: "italic") as? NSFont)?.fontDescriptor.symbolicTraits.contains(.italic) == true,
            "斜体保留")
        expect(attribute(.link, of: "example link") as? URL == URL(string: "https://example.com/page"), "网页链接保留")
        expect(attribute(.link, of: "script link") == nil, "javascript 链接不保留")
        expect(attribute(.backgroundColor, of: "Body with") == nil, "网页的白色底色去掉")
        expect(attribute(RichTextDocument.inlineCode, of: "git status") != nil, "行内代码标记灰底")
        expect(attribute(RichTextDocument.inlineCode, of: "Body with") == nil, "正文不标记灰底")
        expect(attribute(RichTextDocument.inlineCode, of: "Preformatted") == nil, "代码块用整块的底色，不另加行内灰底")
        let codeEnd = string.range(of: "git status").location + 9
        expect(document.attribute(.kern, at: codeEnd, effectiveRange: nil) as? CGFloat == 3, "行内代码右侧留白")
        expect(document.attribute(.kern, at: codeEnd - 10, effectiveRange: nil) as? CGFloat == 3, "行内代码左侧留白")
        let red = (attribute(.foregroundColor, of: "red words") as? NSColor)?.usingColorSpace(.sRGB)
        expect((red?.redComponent ?? 0) > 0.7 && (red?.greenComponent ?? 1) < 0.1, "彩色文字保留原色")
        expect(string.contains("\t•\tFirst point"), "列表带符号")
        let cellStyle = attribute(.paragraphStyle, of: "Alpha") as? NSParagraphStyle
        expect(cellStyle?.textBlocks.first is NSTextTableBlock, "表格用 NSTextTable 排版")
        let quoteStyle = attribute(.paragraphStyle, of: "Quoted words") as? NSParagraphStyle
        expect(quoteStyle?.textBlocks.count == 1, "引用用文字块画出左侧竖线")
        var attachments = 0
        document.enumerateAttribute(.attachment, in: NSRange(location: 0, length: document.length)) { value, _, _ in
            if value != nil { attachments += 1 }
        }
        expect(attachments == 1, "网页图片只留下一个图标，不加载")

        let cached = await loader.richDocument(for: item, limit: 20_000)
        expect(cached === document, "没有图片的文档按条目缓存")
        loader.releaseIdleCaches()
        expect(await loader.richDocument(for: item, limit: 20_000) == nil, "闲置回收后不再接纳加载")
    }

    private static func verifyRTFDImages() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let text = NSMutableAttributedString(
            string: "Picture below\n", attributes: [.font: NSFont(name: "Helvetica", size: 12)!])
        let wrapper = FileWrapper(regularFileWithContents: png(width: 3_000, height: 1_500))
        wrapper.preferredFilename = "photo.png"
        text.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
        let rtfd = try require(
            text.rtfd(from: NSRange(location: 0, length: text.length), documentAttributes: [:]), "RTFD 数据")
        let item = try insertRichText(database, text: "Picture below", formats: [(.flatRTFD, rtfd)])
        guard let document = await loader.richDocument(for: item, limit: 20_000) else { fail("RTFD 应排版为富文本") }
        var images: [FittingImageAttachment] = []
        document.enumerateAttribute(.attachment, in: NSRange(location: 0, length: document.length)) { value, _, _ in
            if let attachment = value as? FittingImageAttachment { images.append(attachment) }
        }
        expect(images.count == 1, "RTFD 中的图片显示出来")
        let image = images.first?.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let pixels = image.map { max($0.width, $0.height) } ?? 0
        expect(pixels > 0 && pixels <= PreviewLoader.richImagePixelSize, "图片降采样到 2,048 px 以内：\(pixels)")
        let container = NSTextContainer(size: NSSize(width: 500, height: 1_000))
        let bounds = images.first?.attachmentBounds(
            for: container, proposedLineFragment: CGRect(x: 0, y: 0, width: 500, height: 20), glyphPosition: .zero,
            characterIndex: 0)
        expect(bounds.map { $0.width <= 490 && abs($0.width / $0.height - 2) < 0.02 } == true, "按宽度等比缩小")
        let again = await loader.richDocument(for: item, limit: 20_000)
        expect(again !== document, "带图片的文档不缓存")
    }

    /// PR #88 审查：文件夹附件读取内容会抛出 Objective-C 异常，只显示文件夹图标。
    private static func verifyFolderAttachment() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FileWrapper(
            directoryWithFileWrappers: ["a.txt": FileWrapper(regularFileWithContents: Data("x".utf8))])
        folder.preferredFilename = "Folder"
        let text = NSMutableAttributedString(string: "Folder below\n")
        text.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: folder)))
        let rtfd = try require(text.rtfd(from: NSRange(location: 0, length: text.length), documentAttributes: [:]))
        let item = try insertRichText(database, text: "Folder below", formats: [(.flatRTFD, rtfd)])
        guard let document = await loader.richDocument(for: item, limit: 20_000) else { fail("RTFD 应排版为富文本") }
        var attachments = 0
        document.enumerateAttribute(.attachment, in: NSRange(location: 0, length: document.length)) { value, _, _ in
            if value != nil, !(value is FittingImageAttachment) { attachments += 1 }
        }
        expect(attachments == 1, "文件夹附件只显示图标，不让 App 退出")
    }

    /// PR #88 审查：第一段只有 RTFD、第二段只有纯文本时，查看和「复制」都包含两段。
    private static func verifyMultipleSegments() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = NSAttributedString(string: "First segment")
        let rtfd = try require(first.rtfd(from: NSRange(location: 0, length: first.length), documentAttributes: [:]))
        let item = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Two", searchText: "First segment"),
            representations: [
                .init(itemIndex: 0, type: UTType.flatRTFD.identifier, data: rtfd),
                .init(itemIndex: 1, type: UTType.utf8PlainText.identifier, data: Data("Second segment".utf8)),
            ])
        expect(await loader.richDocument(for: item, limit: 20_000) == nil, "多段文字不按某一段的格式显示")
        let plain = await loader.plainText(for: item)
        expect(plain == "First segment\nSecond segment", "合并后的正文包含两段：\(plain)")

        // 同一项中 RTFD 只有附件时，正文取这一项的 HTML。
        let file = FileWrapper(regularFileWithContents: png(width: 4, height: 4))
        file.preferredFilename = "image.png"
        let image = NSAttributedString(attachment: NSTextAttachment(fileWrapper: file))
        let imageOnly = try require(
            image.rtfd(from: NSRange(location: 0, length: image.length), documentAttributes: [:]))
        let mixed = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Mixed", searchText: "x²"),
            representations: [
                .init(itemIndex: 0, type: UTType.flatRTFD.identifier, data: imageOnly),
                .init(itemIndex: 0, type: UTType.html.identifier, data: Data("<p>x²</p>".utf8)),
            ])
        let mixedPlain = await loader.plainText(for: mixed)
        expect(mixedPlain == "x²", "只有附件的 RTFD 改用同一项的 HTML：\(mixedPlain)")
    }

    /// PR #88 审查：深色底的单元格保留白字，HTML 和 RTF 的表格都一样。
    private static func verifyCellBackgroundKeepsTextColor() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let html = """
            <table><tr><th style="background-color: #333333; color: #ffffff">Dark head</th></tr>\
            <tr><td style="color: #ffffff">Plain white</td></tr></table>
            """
        let item = try insertRichText(database, text: "Dark head", formats: [(.html, Data(html.utf8))])
        guard let document = await loader.richDocument(for: item, limit: 20_000) else { fail("HTML 应排版为富文本") }
        let string = document.string as NSString
        let head =
            document.attribute(
                .foregroundColor, at: string.range(of: "Dark head").location, effectiveRange: nil) as? NSColor
        expect(head.map(isWhite) == true, "深色表头上的白字保留颜色")
        expect(
            document.attribute(.foregroundColor, at: string.range(of: "Plain white").location, effectiveRange: nil)
                == nil,
            "没有底色的白字去掉颜色")

        let table = NSTextTable()
        table.numberOfColumns = 1
        let block = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
        block.backgroundColor = NSColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 1)
        let style = NSMutableParagraphStyle()
        style.textBlocks = [block]
        let rtfText = NSAttributedString(
            string: "RTF dark cell\n",
            attributes: [
                .paragraphStyle: style, .foregroundColor: NSColor.white, .font: NSFont(name: "Helvetica", size: 12)!,
            ])
        let rtf = try require(rtfText.rtf(from: NSRange(location: 0, length: rtfText.length), documentAttributes: [:]))
        let rtfItem = try insertRichText(database, text: "RTF dark cell", formats: [(.rtf, rtf)])
        guard let rtfDocument = await loader.richDocument(for: rtfItem, limit: 20_000) else { fail("RTF 应排版") }
        let cellBlocks = (rtfDocument.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?
            .textBlocks
        if cellBlocks?.contains(where: { $0.backgroundColor != nil }) == true {
            let color = rtfDocument.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            expect(color.map(isWhite) == true, "RTF 表格深色单元格中的白字保留颜色")
        } else {
            print("SKIP: 系统的 RTF 读写没有保留单元格底色")
        }
    }

    /// PR #88 审查：HTML 指定的字体用本机已安装的第一个，找不到时回退。
    private static func verifyFontFamilies() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let html = """
            <p style="font-family: Georgia, serif">Georgia text</p>\
            <p style="font-family: 'Helvetica Neue', Helvetica"><b>Helvetica bold</b></p>\
            <p style="font-family: 'Not Installed Font', serif">Serif fallback</p>\
            <p style="font-family: 'Not Installed Font'">System fallback</p>\
            <p style="font-family: -apple-system, sans-serif">System text</p>\
            <div style="font-family: Georgia"><p><code>inherited code</code></p><pre>inherited pre</pre></div>
            """
        let item = try insertRichText(database, text: "Georgia text", formats: [(.html, Data(html.utf8))])
        guard let document = await loader.richDocument(for: item, limit: 20_000) else { fail("HTML 应排版为富文本") }
        let string = document.string as NSString
        func font(_ text: String) -> NSFont? {
            document.attribute(.font, at: string.range(of: text).location, effectiveRange: nil) as? NSFont
        }
        let system = NSFont.systemFont(ofSize: 15).familyName
        expect(font("Georgia text")?.familyName == "Georgia", "保留 Georgia")
        expect(font("Helvetica bold")?.familyName == "Helvetica Neue", "用列表中第一个已安装的字体")
        expect(font("Helvetica bold")?.fontDescriptor.symbolicTraits.contains(.bold) == true, "保留粗体")
        expect(font("Serif fallback")?.familyName == "Times", "通用的 serif 用 Times")
        expect(font("System fallback")?.familyName == system, "都没有安装时用系统字体")
        expect(font("System text")?.familyName == system, "-apple-system 用系统字体")
        expect(font("inherited code")?.isFixedPitch == true, "外层指定字体时，代码仍用等宽字体")
        expect(font("inherited pre")?.isFixedPitch == true, "外层指定字体时，预格式化文本仍用等宽字体")
    }

    private static func isWhite(_ color: NSColor) -> Bool {
        guard let color = color.usingColorSpace(.sRGB) else { return false }
        return color.redComponent > 0.95 && color.greenComponent > 0.95 && color.blueComponent > 0.95
    }

    private static func verifyRTFScaling() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let text = NSMutableAttributedString(
            string: "Heading\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 24)])
        text.append(
            NSAttributedString(
                string: "Body text that is longer than the heading.",
                attributes: [.font: NSFont(name: "Times New Roman", size: 12)!, .foregroundColor: NSColor.white]))
        let rtf = try require(text.rtf(from: NSRange(location: 0, length: text.length), documentAttributes: [:]))
        let item = try insertRichText(database, text: text.string, formats: [(.rtf, rtf)])
        guard let document = await loader.richDocument(for: item, limit: 20_000) else { fail("RTF 应排版为富文本") }
        let string = document.string as NSString
        let body = document.attribute(.font, at: string.range(of: "Body").location, effectiveRange: nil) as? NSFont
        let heading = document.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        expect(body?.pointSize == RichTextDocument.bodySize, "RTF 正文缩放到 15 pt")
        expect(heading?.pointSize == 30, "其他字号按同样的比例缩放")
        expect(body?.familyName == "Times New Roman", "RTF 保留原来的字体")
        expect(
            document.attribute(.foregroundColor, at: string.range(of: "Body").location, effectiveRange: nil) == nil,
            "深色主题复制的白字去掉颜色，浅色模式下也看得见")
        let truncated = await loader.richDocument(for: item, limit: 5)
        expect(truncated?.string == "Headi", "按字数截断")
    }

    private static func verifyOversizedHTML() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let big = "<p>" + String(repeating: "x", count: PreviewLoader.maximumHTMLByteCount) + "</p>"
        let item = try insertRichText(database, text: "x", formats: [(.html, Data(big.utf8))])
        expect(await loader.richDocument(for: item, limit: 20_000) == nil, "过大的 HTML 只显示纯文本")
    }

    // MARK: - 渲染

    private static func verifyRendering(dark: Bool) async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try insertRichText(database, text: "Rich Title", formats: [(.html, Data(html.utf8))])
        let (window, host, state) = present(item, previews: loader, dark: dark)
        defer { window.orderOut(nil) }
        await eventually("查看窗口用 NSTextView 显示富文本") { textView(in: host) != nil }
        guard let textView = textView(in: host) else { fail("没有 NSTextView") }
        expect(textView.usesAdaptiveColorMappingForDarkAppearance, "打开深色模式的颜色映射")
        expect(!textView.isEditable && textView.isSelectable, "只读，可以选中")
        expect(textView.textLayoutManager == nil, "用 TextKit 1 排版表格")
        // 设置 WDROP_RICH_TEXT_DUMP 为一个目录时，保存渲染结果供人工核对。
        if let directory = ProcessInfo.processInfo.environment["WDROP_RICH_TEXT_DUMP"],
            let data = rendered(host)?.representation(using: .png, properties: [:])
        {
            try data.write(to: URL(filePath: directory).appending(path: "rich-text-\(dark ? "dark" : "light").png"))
        }
        let text = visibleText(host).joined(separator: " ")
        for word in ["Rich Title", "First point", "Alpha", "Quoted words"] {
            expect(text.contains(word), "\(dark ? "深色" : "浅色")模式下能看清「\(word)」：\(text)")
        }
        // 黑色的标题在深色模式下换成浅色，浅色模式下保持深色。
        guard let bitmap = rendered(textView),
            let titleRect = textView.layoutManager.map({ manager in
                let range = (textView.string as NSString).range(of: "Rich Title")
                let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                return manager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer!)
                    .offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
            })
        else { fail("无法渲染标题") }
        var extreme: CGFloat = dark ? 0 : 3
        let scale = CGFloat(bitmap.pixelsWide) / textView.bounds.width
        for y in Int(titleRect.minY * scale)..<Int(titleRect.maxY * scale) {
            for x in Int(titleRect.minX * scale)..<Int(titleRect.maxX * scale) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.9 else {
                    continue
                }
                let sum = color.redComponent + color.greenComponent + color.blueComponent
                extreme = dark ? max(extreme, sum) : min(extreme, sum)
            }
        }
        expect(dark ? extreme > 2.4 : extreme < 0.6, "\(dark ? "深色" : "浅色")模式下标题的颜色：\(extreme)")

        // 行内代码左侧留白处有灰底：浅色模式比旁边的空白暗，深色模式比旁边亮。
        guard let page = rendered(host), let manager = textView.layoutManager, let container = textView.textContainer
        else { fail("无法渲染行内代码") }
        let codeRange = (textView.string as NSString).range(of: "git status")
        let codeRect = manager.boundingRect(
            forGlyphRange: manager.glyphRange(forCharacterRange: codeRange, actualCharacterRange: nil), in: container
        ).offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        func brightness(at point: CGPoint) -> CGFloat {
            var point = textView.convert(point, to: host)
            if !host.isFlipped { point.y = host.bounds.height - point.y }
            let pageScale = CGFloat(page.pixelsWide) / host.bounds.width
            guard
                let color = page.colorAt(x: Int(point.x * pageScale), y: Int(point.y * pageScale))?
                    .usingColorSpace(.sRGB)
            else { return -1 }
            return color.redComponent + color.greenComponent + color.blueComponent
        }
        let inside = brightness(at: CGPoint(x: codeRect.minX - 1.5, y: codeRect.midY))
        // 上一段（标题）的段后距中没有字
        let outside = brightness(at: CGPoint(x: codeRect.minX - 1.5, y: codeRect.minY - 3))
        expect(
            dark ? inside - outside > 0.1 : outside - inside > 0.1,
            "\(dark ? "深色" : "浅色")模式下行内代码有灰底：\(inside) / \(outside)")
        expect(state.isPresented, "预览保持打开")
    }

    /// 复制后换成「已复制」和对勾，按钮的大小不变，底部胶囊的高度也就不变。
    private static func verifyCopyLabelKeepsSize() {
        for title: LocalizedStringKey in ["Copy", "Copy Full Text", "Copy Link"] {
            let sizes = [false, true].map { copied in
                NSHostingView(rootView: CopyFeedbackLabel(title: title, isCopied: copied).font(.system(size: 12)))
                    .fittingSize
            }
            expect(sizes[0] == sizes[1], "复制前后按钮的大小相同：\(sizes)")
        }
    }

    /// 从编辑器复制的代码仍按纯文本着色，不按原格式显示。
    private static func verifyCodeStaysHighlighted() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let code = "func greet(_ name: String) -> String {\n    return \"Hi \\(name)\"\n}"
        let html = "<pre style=\"background: #1e1e1e; color: #d4d4d4\">\(code)</pre>"
        let item = try insertRichText(database, text: code, formats: [(.html, Data(html.utf8))])
        let (window, host, _) = present(item, previews: loader, dark: false)
        defer { window.orderOut(nil) }
        await eventually("代码显示出来") { visibleText(host).joined(separator: " ").contains("greet") }
        expect(textView(in: host) == nil, "代码不用富文本显示")
    }

    /// ST-26、CB-36：修改成纯文字后显示新内容，撤销后恢复原格式；条目 ID 不变。
    private static func verifyEditedDocument() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try insertRichText(
            database, text: "ORIGINAL HEADING", formats: [(.html, Data("<h1>ORIGINAL HEADING</h1>".utf8))])
        let originalFormats = try require(database.itemAndRepresentations(id: original.id)).representations.map {
            Representation.Content(itemIndex: $0.itemIndex, type: $0.type, data: $0.data)
        }
        let (window, host, state) = present(original, previews: loader, dark: false)
        defer { window.orderOut(nil) }
        await eventually("显示原来的富文本") { textView(in: host)?.string == "ORIGINAL HEADING" }

        var edited = original
        edited.kind = .text
        edited.searchText = "EDITED BODY"
        let plain = Representation.Content(
            itemIndex: 0, type: UTType.utf8PlainText.identifier, data: Data("EDITED BODY".utf8))
        try database.replaceContent(of: original.id, with: edited, representations: [plain])
        state.item = try database.item(id: original.id)
        await eventually("修改后显示新的纯文字") {
            textView(in: host) == nil && visibleText(host).joined(separator: " ").contains("EDITED BODY")
        }
        try database.replaceContent(of: original.id, with: original, representations: originalFormats)
        state.item = try database.item(id: original.id)
        await eventually("撤销后恢复原格式") { textView(in: host)?.string == "ORIGINAL HEADING" }
    }

    /// 晚到的旧富文本不能盖住新选中的条目。
    private static func verifyLateDocumentDoesNotOverwrite() async throws {
        let (loader, database, root) = try makeLoader()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try insertRichText(
            database, text: "OLD RICH DOCUMENT", formats: [(.html, Data("<h1>OLD RICH DOCUMENT</h1>".utf8))])
        let new = try database.insert(Item(zone: .clipboard, kind: .text, title: "New", searchText: "NEW PLAIN TEXT"))
        let started = DispatchSemaphore(value: 0)
        let release = DispatchGroup()
        release.enter()
        try await database.writer.write { db in
            db.trace { event in
                guard case .statement(let statement) = event, statement.sql.contains("FROM \"representation\"") else {
                    return
                }
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let (window, host, state) = present(old, previews: loader, dark: false)
        defer { window.orderOut(nil) }
        expect(await wait(started), "旧条目的读取已经开始")
        state.item = new
        await eventually("切换后显示新条目") { visibleText(host).joined(separator: " ").contains("NEW PLAIN TEXT") }
        release.leave()
        try await database.writer.read { _ in }
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(25))
            let text = visibleText(host).joined(separator: " ")
            expect(text.contains("NEW PLAIN TEXT") && !text.contains("OLD"), "旧富文本没有盖住新条目")
            expect(textView(in: host) == nil, "新条目是纯文本")
        }
    }

    // MARK: - 工具

    /// 屏幕外的窗口，不显示给用户，也不改变前台 App。
    private static func present(
        _ item: Item, previews: PreviewLoader, dark: Bool
    ) -> (NSWindow, NSView, QuickLookController.State) {
        let state = QuickLookController.State()
        state.item = item
        state.isPresented = true
        let host = NSHostingView(
            rootView: QuickLookView(state: state, previews: previews, onOpen: { _ in }))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: CGRect(x: -20_000, y: -20_000, width: 720, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.colorSpace = .sRGB
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host, state)
    }

    private static func textView(in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView { return textView }
        for subview in view.subviews {
            if let found = textView(in: subview) { return found }
        }
        return nil
    }

    private static func png(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    private static func visibleText(_ view: NSView) -> [String] {
        guard let image = rendered(view)?.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
    }

    private static func rendered(_ view: NSView) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private static func wait(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 3) == .success)
            }
        }
    }

    private static func eventually(_ message: String, _ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() {
                checks += 1
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail(message)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fail(message) }
        checks += 1
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}

private struct RequireError: Error, CustomStringConvertible {
    let description: String
}

/// 测试中没有 swift-testing，取值失败时直接报错。
private func require<T>(_ value: T?, _ message: String = "缺少值") throws -> T {
    guard let value else { throw RequireError(description: message) }
    return value
}
