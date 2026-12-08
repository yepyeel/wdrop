import AppKit
import Core
import Testing
import UniformTypeIdentifiers

@testable import Capture

/// 类型判定、标题和内容指纹（PRD-04 §3、PRD-00 §8.3）。
struct ClipboardEntryTests {
    private static func text(_ string: String, type: UTType = .utf8PlainText) -> Representation.Content {
        .init(itemIndex: 0, type: type.identifier, data: Data(string.utf8))
    }

    private static func entry(_ formats: [Representation.Content]) -> ClipboardEntry? {
        ClipboardEntry(ClipboardSnapshot(formats: formats, sourceApp: "com.apple.Notes", sourceAppName: "备忘录"))
    }

    @Test func plainTextUsesTheFirstLineAsTitle() throws {
        let entry = try #require(Self.entry([Self.text("\n  第一行  \n第二行")]))

        #expect(entry.item.kind == .text)
        #expect(entry.item.zone == .clipboard)
        #expect(entry.item.storage == .copy)
        #expect(entry.item.title == "第一行")
        #expect(entry.item.searchText == "第一行  \n第二行")
        #expect(entry.item.sourceAppName == "备忘录")
    }

    @Test func whitespaceOnlyIsNotRecorded() {
        #expect(Self.entry([Self.text(" \n\t ")]) == nil)
    }

    @Test func richTextNeedsRTFOrHTML() throws {
        let entry = try #require(Self.entry([Self.text("加粗"), Self.text("<b>加粗</b>", type: .html)]))

        #expect(entry.item.kind == .richText)
        #expect(entry.representations.count == 2)
    }

    /// CB-27：同一次复制中只有 RTFD 的一段也补上纯文本，查看窗口和「复制」用同一份正文；附件不算文字。
    @Test func rtfdOnlySegmentGetsPlainText() throws {
        let file = FileWrapper(regularFileWithContents: Data("x".utf8))
        file.preferredFilename = "note.txt"
        let text = NSMutableAttributedString(string: "RTFD part ")
        text.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: file)))
        let rtfd = try #require(text.rtfd(from: NSRange(location: 0, length: text.length), documentAttributes: [:]))
        let formats: [Representation.Content] = [
            .init(itemIndex: 0, type: UTType.flatRTFD.identifier, data: rtfd),
            .init(itemIndex: 1, type: UTType.utf8PlainText.identifier, data: Data("Plain part".utf8)),
        ]
        let entry = try #require(Self.entry(formats))

        #expect(entry.item.kind == .richText)
        let plain = try #require(
            entry.representations.first { $0.itemIndex == 0 && $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: plain.data, as: UTF8.self) == "RTFD part ")
    }

    /// CB-27：只有附件的 RTFD 不算文字，不补空的纯文本；同一次复制中其他项的文字照常记录。
    @Test func attachmentOnlyRTFDDoesNotHideOtherText() throws {
        let rtfd = try Self.attachmentOnlyRTFD()
        let entry = try #require(
            Self.entry([
                .init(itemIndex: 0, type: UTType.flatRTFD.identifier, data: rtfd),
                .init(itemIndex: 1, type: UTType.utf8PlainText.identifier, data: Data("Plain part".utf8)),
            ]))

        #expect(entry.item.searchText == "Plain part")
        #expect(!entry.representations.contains { $0.itemIndex == 0 && $0.type == UTType.utf8PlainText.identifier })
    }

    /// CB-27：同一项中 RTFD 只有附件时，改用这一项的 HTML 提取文字。
    @Test func attachmentOnlyRTFDFallsBackToHTML() throws {
        let rtfd = try Self.attachmentOnlyRTFD()
        let entry = try #require(
            Self.entry([
                .init(itemIndex: 0, type: UTType.flatRTFD.identifier, data: rtfd),
                .init(itemIndex: 0, type: UTType.html.identifier, data: Data("<p>x²</p>".utf8)),
            ]))

        #expect(entry.item.kind == .richText)
        #expect(entry.item.searchText == "x²")
        let plain = try #require(entry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: plain.data, as: UTF8.self) == "x²")
    }

    private static func attachmentOnlyRTFD() throws -> Data {
        let file = FileWrapper(regularFileWithContents: png())
        file.preferredFilename = "image.png"
        let text = NSAttributedString(attachment: NSTextAttachment(fileWrapper: file))
        return try #require(text.rtfd(from: NSRange(location: 0, length: text.length), documentAttributes: [:]))
    }

    /// CB-02、CB-03、CB-22：只有 HTML 时仍可记录、搜索，并粘贴完整的纯文本。
    @Test func htmlWithoutPlainTextIsRecorded() throws {
        let html = Self.text("<p>会议 <b>纪要</b> &amp; &#x4E2D;文</p><p>下一行<br>第三行</p>", type: .html)
        let entry = try #require(Self.entry([html]))

        #expect(entry.item.kind == .richText)
        #expect(entry.item.title == "会议 纪要 & 中文")
        #expect(entry.item.searchText == "会议 纪要 & 中文\n下一行\n第三行")
        #expect(entry.representations.first == html, "原始 HTML 必须保留，普通粘贴才能还原样式")
        let plain = try #require(entry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: plain.data, as: UTF8.self) == entry.item.searchText)
    }

    /// CB-02、D-13：提取可见文字，不把脚本、样式、网页标题或注释混入搜索和纯文本。
    @Test func htmlTextExcludesNonContentNodes() throws {
        let html = """
            <html><head><title>页面标题</title><style>body { color: red; }</style></head>
            <body><p>可见<!-- 注释 --><b>文字</b></p><script>alert('脚本')</script></body></html>
            """
        let entry = try #require(Self.entry([Self.text(html, type: .html)]))

        #expect(entry.item.searchText == "可见文字")
    }

    /// CB-22：搜索字段的 100,000 字限制不能截断 HTML 的纯文本粘贴内容。
    @Test func htmlPlainTextIsNotTruncatedToSearchLimit() throws {
        let text = String(repeating: "中", count: ClipboardEntry.maximumSearchTextLength + 10)
        let entry = try #require(Self.entry([Self.text("<p>\(text)</p>", type: .html)]))
        let plain = try #require(entry.representations.first { $0.type == UTType.utf8PlainText.identifier })

        #expect(entry.item.searchText.count == ClipboardEntry.maximumSearchTextLength)
        #expect(String(decoding: plain.data, as: UTF8.self) == text)
    }

    /// U-05、CB-22：仅含 HTML 的 <pre> 经剪贴板采集后，补出的 UTF-8 文本保留首尾空格与制表符；普通段落不带多余换行。
    @Test func htmlPreformattedWhitespaceAndTabsSurviveCapture() throws {
        let preEntry = try #require(Self.entry([Self.text("<pre>  A\nB  </pre>", type: .html)]))
        let prePlain = try #require(preEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: prePlain.data, as: UTF8.self) == "  A\nB  ")
        #expect(preEntry.item.searchText == "A\nB")

        let tabEntry = try #require(Self.entry([Self.text("<pre>A\tB</pre>", type: .html)]))
        let tabPlain = try #require(tabEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: tabPlain.data, as: UTF8.self) == "A\tB")

        let paraEntry = try #require(Self.entry([Self.text("<p>Hello</p>", type: .html)]))
        let paraPlain = try #require(paraEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: paraPlain.data, as: UTF8.self) == "Hello")

        let commentEntry = try #require(Self.entry([Self.text("<pre>A<!-- note -->\nB</pre>", type: .html)]))
        let commentPlain = try #require(
            commentEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: commentPlain.data, as: UTF8.self) == "A\nB")

        let codeEntry = try #require(Self.entry([Self.text("<pre>if x < 10:\n\treturn x</pre>", type: .html)]))
        let codePlain = try #require(codeEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: codePlain.data, as: UTF8.self) == "if x < 10:\n\treturn x")

        let singleCellEntry = try #require(Self.entry([Self.text("<table><tr><td>A</td></tr></table>", type: .html)]))
        let singleCellPlain = try #require(
            singleCellEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: singleCellPlain.data, as: UTF8.self) == "A")

        // CRLF 注释换行、含空单元格的表格及截断的 <pre / </pre 标签均不崩溃且保留正确列位与换行。
        let crlfEntry = try #require(Self.entry([Self.text("<pre>A<!-- note -->\r\nB</pre>", type: .html)]))
        let crlfPlain = try #require(crlfEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        let crlfText = String(decoding: crlfPlain.data, as: UTF8.self)
        #expect(crlfText == "A\nB" || crlfText == "A\r\nB")

        let sparseTableEntry = try #require(
            Self.entry([Self.text("<table><tr><td>A</td><td></td><td>C</td></tr></table>", type: .html)]))
        let sparseTablePlain = try #require(
            sparseTableEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: sparseTablePlain.data, as: UTF8.self) == "A\t\tC")

        let emptyBlockCellEntry = try #require(
            Self.entry([Self.text("<table><tr><td>A</td><td><p></p></td><td>C</td></tr></table>", type: .html)]))
        let emptyBlockCellPlain = try #require(
            emptyBlockCellEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: emptyBlockCellPlain.data, as: UTF8.self) == "A\t\tC")

        let styledCellEntry = try #require(
            Self.entry([
                Self.text("<table><tr><td><b>A</b> <i>B</i></td><td><p></p></td><td>C</td></tr></table>", type: .html)
            ]))
        let styledCellPlain = try #require(
            styledCellEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: styledCellPlain.data, as: UTF8.self) == "A B\t\tC")

        let nbspCellEntry = try #require(
            Self.entry([
                Self.text("<table><tr><td>A</td><td>&nbsp;<b>2</b>x</td><td>C</td></tr></table>", type: .html)
            ]))
        let nbspCellPlain = try #require(
            nbspCellEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: nbspCellPlain.data, as: UTF8.self) == "A\t\u{00A0}2x\tC")

        let brBeforeEmptyBlockCellEntry = try #require(
            Self.entry([Self.text("<table><tr><td>A<br><p></p></td><td>C</td></tr></table>", type: .html)]))
        let brBeforeEmptyBlockCellPlain = try #require(
            brBeforeEmptyBlockCellEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: brBeforeEmptyBlockCellPlain.data, as: UTF8.self) == "A\n\tC")

        let brBeforeEmptyBlockDivEntry = try #require(
            Self.entry([Self.text("<div>A<br><p></p></div>", type: .html)]))
        let brBeforeEmptyBlockDivPlain = try #require(
            brBeforeEmptyBlockDivEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: brBeforeEmptyBlockDivPlain.data, as: UTF8.self) == "A\n")

        _ = HTMLText.rawPlainText(from: Data("hello\n<pre".utf8))
        _ = HTMLText.rawPlainText(from: Data("hello\n</pre".utf8))
    }

    /// CB-03、CB-22：无 BOM 的原生 UTF-16 按本机字节序、外部 UTF-16 按大端序解码；`public.url` 附带说明文字或图片时正确归类为链接。
    @Test func nativeUTF16AndPublicURLAreDecodedCleanly() throws {
        let nativeUTF16Data = "Hello".data(using: .utf16LittleEndian)!
        let utf16Entry = try #require(
            Self.entry([.init(itemIndex: 0, type: UTType.utf16PlainText.identifier, data: nativeUTF16Data)]))
        let utf16Plain = try #require(utf16Entry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: utf16Plain.data, as: UTF8.self) == "Hello")

        let externalUTF16BEData = "Hello".data(using: .utf16BigEndian)!
        let externalEntry = try #require(
            Self.entry([
                .init(itemIndex: 0, type: UTType.utf16ExternalPlainText.identifier, data: externalUTF16BEData)
            ]))
        let externalPlain = try #require(
            externalEntry.representations.first { $0.type == UTType.utf8PlainText.identifier })
        #expect(String(decoding: externalPlain.data, as: UTF8.self) == "Hello")

        let urlAndNote = try #require(
            Self.entry([
                .init(itemIndex: 0, type: UTType.url.identifier, data: Data("https://example.com".utf8)),
                .init(itemIndex: 1, type: UTType.plainText.identifier, data: Data("annotation".utf8)),
            ]))
        #expect(urlAndNote.item.kind == .link)
        #expect(urlAndNote.item.searchText == "https://example.com")
        #expect(
            urlAndNote.representations.contains {
                $0.itemIndex == 0 && $0.type == UTType.utf8PlainText.identifier
                    && String(decoding: $0.data, as: UTF8.self) == "https://example.com"
            })
        #expect(
            urlAndNote.representations.contains {
                $0.itemIndex == 1 && $0.type == UTType.utf8PlainText.identifier
                    && String(decoding: $0.data, as: UTF8.self) == "annotation"
            })

        let urlAndPNG = try #require(
            Self.entry([
                .init(itemIndex: 0, type: UTType.url.identifier, data: Data("https://example.com".utf8)),
                .init(itemIndex: 1, type: UTType.png.identifier, data: Data([0x89, 0x50, 0x4E, 0x47])),
            ]))
        #expect(urlAndPNG.item.kind == .link)
    }

    /// CB-03：来源已经提供纯文本时，以其内容为准，不用 HTML 转换结果覆盖它。
    @Test func htmlKeepsExistingPlainText() throws {
        let formats = [Self.text("<p>HTML 内容</p>", type: .html), Self.text("  原始纯文本\n")]
        let entry = try #require(Self.entry(formats))

        #expect(entry.representations == formats)
        #expect(entry.item.searchText == "原始纯文本")
    }

    /// CB-03：补出的纯文本属于原来的 NSPasteboardItem，不新建第 0 项。
    @Test func htmlPlainTextKeepsItsPasteboardItemIndex() throws {
        let html = Representation.Content(itemIndex: 2, type: UTType.html.identifier, data: Data("<b>Hello</b>".utf8))
        let entry = try #require(Self.entry([html]))

        #expect(entry.representations.map(\.itemIndex) == [2, 2])
        #expect(entry.representations.map(\.type) == [UTType.html.identifier, UTType.utf8PlainText.identifier])
    }

    @Test func htmlWithUTF16EncodingKeepsChineseText() throws {
        let html = Representation.Content(
            itemIndex: 0, type: UTType.html.identifier, data: try #require("<p>中文内容</p>".data(using: .utf16)))

        let entry = try #require(Self.entry([html]))
        #expect(entry.item.searchText == "中文内容")
    }

    /// D-13：HTML 的外部实体不能读取本地文件，网络实体也由同一选项禁用。
    @Test func htmlDoesNotLoadExternalEntities() throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID()).txt")
        try Data("external-entity-sentinel".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let html = """
            <!DOCTYPE html [<!ENTITY external SYSTEM "\(file.absoluteString)">]>
            <html><body><p>可见文字 &external;</p></body></html>
            """

        let entry = try #require(Self.entry([Self.text(html, type: .html)]))

        #expect(entry.item.searchText.contains("可见文字"))
        #expect(!entry.item.searchText.contains("external-entity-sentinel"))
    }

    @Test func singleWebURLIsALink() throws {
        #expect(Self.entry([Self.text(" https://developer.apple.com/documentation ")])?.item.kind == .link)
        #expect(Self.entry([Self.text("https://a.com https://b.com")])?.item.kind == .text)
        #expect(Self.entry([Self.text("ftp://example.com")])?.item.kind == .text)
    }

    @Test func hexTextIsAColor() throws {
        #expect(Self.entry([Self.text("#3a7bff")])?.item.title == "#3A7BFF")
        #expect(Self.entry([Self.text("#fff")])?.item.kind == .color)
        #expect(Self.entry([Self.text("#12345")])?.item.kind == .text)
    }

    @Test @MainActor func systemColorIsAColor() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([NSColor(srgbRed: 1, green: 0, blue: 0.5, alpha: 1)])
        guard
            case .snapshot(let snapshot) = ClipboardSnapshot.read(
                from: pasteboard, policy: ClipboardPolicy(), ownBundleID: "", sourceApp: nil)
        else {
            Issue.record("剪贴板中的颜色没有读出来")
            return
        }

        let entry = try #require(ClipboardEntry(snapshot))

        #expect(entry.item.kind == .color)
        #expect(entry.item.title == "#FF0080")
    }

    @Test func imageWithoutTextIsAnImage() throws {
        let entry = try #require(Self.entry([.init(itemIndex: 0, type: UTType.png.identifier, data: Self.png())]))

        #expect(entry.item.kind == .image)
        #expect(entry.item.title.isEmpty)
    }

    /// 表格等 App 同时放入文字和图片时，按文字记录。
    @Test func textWinsOverImage() throws {
        let formats = [Self.text("A1\tB1"), .init(itemIndex: 0, type: UTType.png.identifier, data: Self.png())]

        #expect(Self.entry(formats)?.item.kind == .text)
    }

    @Test func sameContentHasTheSameHash() throws {
        let first = try #require(Self.entry([Self.text("相同")]))
        let second = try #require(Self.entry([Self.text("相同")]))
        let other = try #require(Self.entry([Self.text("不同")]))

        #expect(first.item.contentHash == second.item.contentHash)
        #expect(first.item.contentHash != other.item.contentHash)
    }

    /// CB-06：没有放得下的完整图片时，保存一张缩小的预览图。
    @Test func oversizedImageKeepsAPreview() throws {
        var snapshot = ClipboardSnapshot(formats: [])
        snapshot.oversizedImage = Self.png(width: 3_000, height: 200)

        let entry = try #require(ClipboardEntry(snapshot))

        #expect(entry.item.kind == .image)
        #expect(entry.item.isPreviewOnly)
        let preview = try #require(entry.representations.first)
        let size = try #require(NSImage(data: preview.data)?.representations.first)
        #expect(preview.type == UTType.png.identifier)
        #expect(max(size.pixelsWide, size.pixelsHigh) == ClipboardEntry.previewImageSize)
    }

    /// CB-08：复制文件记录为引用；多个文件记录为一个堆。
    @Test func filesAreReferences() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try ["a.pdf", "b.pdf"].map { name in
            let url = directory.appending(path: name)
            try Data("%PDF".utf8).write(to: url)
            return url
        }

        let single = try #require(ClipboardEntry(ClipboardSnapshot(formats: [], fileURLs: [urls[0]])))
        #expect(single.item.storage == .reference)
        #expect(single.item.kind == .pdf)
        #expect(single.item.title == "a.pdf")
        #expect(single.item.bookmark != nil)
        #expect(single.item.lastKnownPath == urls[0].path(percentEncoded: false))
        #expect(single.files.isEmpty)

        let stack = try #require(ClipboardEntry(ClipboardSnapshot(formats: [], fileURLs: urls)))
        #expect(stack.item.kind == .pdf)
        #expect(stack.item.title == "a.pdf, b.pdf")
        #expect(stack.files.map(\.title) == ["a.pdf", "b.pdf"])
        #expect(stack.item.contentHash != single.item.contentHash)
    }

    private static func png(width: Int = 4, height: Int = 4) -> Data {
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return image.representation(using: .png, properties: [:])!
    }

    // MARK: - 用户写的文字（ST-26、ST-27）

    @Test func writtenTextIsClassifiedLikeCopiedText() throws {
        let note = try #require(ClipboardEntry(text: "第一行\n第二行"))
        #expect(note.item.kind == .text && note.item.title == "第一行")
        #expect(note.item.sourceApp == nil && note.item.contentHash != nil)
        #expect(note.representations.map(\.type) == [UTType.utf8PlainText.identifier])

        #expect(ClipboardEntry(text: "https://example.com/a")?.item.kind == .link)
        let color = try #require(ClipboardEntry(text: "#ff8800"))
        #expect(color.item.kind == .color && color.item.title == "#FF8800")
    }

    @Test func blankWrittenTextIsRejected() {
        #expect(ClipboardEntry(text: "  \n\t") == nil)
    }

    /// CB-06 的大小上限只针对剪贴板：用户写的内容不能被截短。
    @Test func writtenTextIsNeverTruncated() throws {
        let text = String(repeating: "长", count: 8_000_000)
        let entry = try #require(ClipboardEntry(text: text))

        #expect(!entry.item.isPreviewOnly)
        #expect(entry.representations.first?.data.count == text.utf8.count)
    }

    @Test func writtenSecretsAreMarkedSensitive() throws {
        let entry = try #require(ClipboardEntry(text: "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"))
        #expect(entry.item.isSensitive)
    }

    /// CB-05、CB-36：改过内容的剪贴板条目按新内容去重：再复制新内容时移到最前，复制原来的内容是新的一条。
    @Test func editedClipboardItemsAreDeduplicatedByTheirNewContent() throws {
        let database = try AppDatabase.inMemory()
        let original = try #require(Self.entry([Self.text("原来的文字")]))
        let saved = try database.saveClipboardItem(original.item, representations: original.representations)
        let edited = try #require(ClipboardEntry(text: "改过的文字"))
        try database.replaceContent(of: saved.id, with: edited.item, representations: edited.representations)

        let copiedAgain = try #require(Self.entry([Self.text("改过的文字")]))
        let merged = try database.saveClipboardItem(copiedAgain.item, representations: copiedAgain.representations)
        #expect(merged.id == saved.id)

        let copiedOriginal = try #require(Self.entry([Self.text("原来的文字")]))
        let added = try database.saveClipboardItem(
            copiedOriginal.item, representations: copiedOriginal.representations)
        #expect(added.id != saved.id)
        #expect(try database.items(in: .clipboard).count == 2)
    }
}
