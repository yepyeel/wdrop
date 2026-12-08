import AppKit
import Core
import Search
import Storage
import SwiftUI

/// SH-11：保留同一份真实 StorageView，验证“最大条目”的 ItemIcon 状态在闲置后释放。
/// 只使用合成图片、内存数据库及屏幕外的测试窗口，不读取用户数据。
@main
enum StorageIdleMemoryTests {
    private static var checks = 0

    static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let fixture = try Fixture()
        let model = fixture.model
        let previews = model.previews
        let hosting = NSHostingView(rootView: StorageView(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 1_800),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer {
            window.close()
            window.contentView = nil
        }

        model.isWindowOpen = true
        window.orderFront(nil)
        await eventually("存储页的十个 ItemIcon 完成真实缩略图加载") {
            hosting.layoutSubtreeIfNeeded()
            return previews.thumbnailCacheStatistics.count == 10 && previews.activeImageLoadCount == 0
        }
        await settle(hosting)
        expect(
            previews.thumbnailCacheStatistics.bytes == fixture.items.count * 64 * 64 * 4,
            "存储页为 18 pt 图标缓存 64 px 图片")
        let images = await fixture.imageReferences()
        expect(images.allSatisfy { $0.value != nil }, "最大条目的十张图片均已加载")
        let cardBytes = await previews.image(for: fixture.items[0])?.decodedByteCount
        expect(cardBytes == 480 * 480 * 4, "同一张图在卡片中仍加载 480 px")
        expect(previews.thumbnailCacheStatistics.count == 11, "列表图标和卡片分别使用各自尺寸的缓存")
        let initialStarts = previews.imageLoadStartCount

        model.isWindowOpen = false
        window.orderOut(nil)
        await settle(hosting)
        expect(images.allSatisfy { $0.value != nil }, "短暂关闭保留已加载图片")
        previews.releaseIdleCaches()
        await settle(hosting)
        expect(previews.thumbnailCacheStatistics.count == 0, "共享图片缓存已清空")
        expect(images.allSatisfy { $0.value != nil }, "单独清缓存仍由真实 ItemIcon 的状态持有图片")

        // 和生产闲置回调相同，保留窗口、HostingView 和 StorageView，只释放内容。
        model.releaseIdleContent()
        await eventually("闲置后最大条目的图片弱引用全部失效") {
            hosting.layoutSubtreeIfNeeded()
            return images.allSatisfy { $0.value == nil }
        }
        expect(model.section == .settings(.storage), "释放后保留存储页面位置")
        expect(previews.activeImageLoadCount == 0, "隐藏的存储页面没有继续加载图片")

        _ = try fixture.database.insert(Item(zone: .clipboard, kind: .text, title: "Idle update"))
        await settle(hosting)
        expect(images.allSatisfy { $0.value == nil }, "闲置期间数据库更新不会重新持有旧图片")
        expect(previews.imageLoadStartCount == initialStarts, "闲置期间没有新缩略图任务")

        previews.resumeLoading()
        model.isWindowOpen = true
        window.orderFront(nil)
        await eventually("重新打开存储页后十张图片重新生成") {
            hosting.layoutSubtreeIfNeeded()
            return previews.thumbnailCacheStatistics.count == 10 && previews.activeImageLoadCount == 0
        }
        await settle(hosting)
        expect(previews.imageLoadStartCount == initialStarts + 10, "重开沿用原视图并重新加载最大条目的图片")
        let reloaded = await fixture.imageReferences()
        expect(reloaded.allSatisfy { $0.value != nil }, "重开后的图片正常显示")

        model.isWindowOpen = false
        window.orderOut(nil)
        model.releaseIdleContent()
        previews.releaseIdleCaches()
        await eventually("第二次闲置仍能释放图片") {
            hosting.layoutSubtreeIfNeeded()
            return reloaded.allSatisfy { $0.value == nil }
        }

        try await verifyInspectorIdleAndSensitiveRelease()
        try await verifyFullPlainTextAndRichTextCharacterBoundary()
        try await verifyNarrowSelectionActionBarFits()
        print("PASS: \(checks) storage & inspector regressions")
    }

    /// U-06、CB-15、SH-11：验证右侧预览抽屉在同 ID 标记为敏感时立刻释放预览并遮罩，以及闲置释放后不残留图片强引用。
    private static func verifyInspectorIdleAndSensitiveRelease() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let previews = model.previews
        model.section = .clipboard
        model.layout = .list
        model.showsInspector = true

        let hosting = NSHostingView(rootView: ItemBrowser(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 760, height: 640),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer {
            window.close()
            window.contentView = nil
        }

        model.isWindowOpen = true
        window.orderFront(nil)
        await eventually("管理窗口加载剪贴板图片条目") {
            hosting.layoutSubtreeIfNeeded()
            return model.result.rows.count == fixture.items.count
        }

        let first = fixture.items[0]
        model.selection = [first.id]
        await eventually("右侧预览抽屉为选中的图片解码 480 px 预览") {
            hosting.layoutSubtreeIfNeeded()
            return previews.thumbnailCacheStatistics.bytes >= 480 * 480 * 4 && previews.activeImageLoadCount == 0
        }
        await settle(hosting)
        let firstRef = WeakImage(await previews.image(for: first)?.image)
        expect(firstRef.value != nil, "单选图片后预览抽屉持有图片")

        // 在管理窗口保持同一条目选中时从外部标记为敏感，面板必须立刻遮罩并释放预览图片。
        previews.releaseIdleCaches()
        previews.resumeLoading()
        _ = try fixture.database.setSensitive(true, for: [first.id])
        await eventually("同一条目标记为敏感后，预览抽屉立即释放图片") {
            hosting.layoutSubtreeIfNeeded()
            return firstRef.value == nil
        }

        // 选中另一张非敏感图片，验证关闭窗口并闲置释放后预览抽屉不残留图片。
        let second = fixture.items[1]
        model.selection = [second.id]
        await eventually("切换到非敏感图片后重新解码 480 px 预览") {
            hosting.layoutSubtreeIfNeeded()
            return previews.thumbnailCacheStatistics.bytes >= 480 * 480 * 4 && previews.activeImageLoadCount == 0
        }
        await settle(hosting)
        let secondRef = WeakImage(await previews.image(for: second)?.image)
        expect(secondRef.value != nil, "第二张图片已加载到预览抽屉")

        model.isWindowOpen = false
        window.orderOut(nil)
        previews.releaseIdleCaches()
        model.releaseIdleContent()
        await eventually("闲置回收后右侧预览抽屉释放上一次预览图片") {
            hosting.layoutSubtreeIfNeeded()
            return secondRef.value == nil
        }
    }

    /// U-05、CB-22：验证快速查看读取全部 itemIndex 与 RTF 原文，且富文本按 Swift 字符边界截断，不因 UTF-16 提前截短 emoji。
    private static func verifyFullPlainTextAndRichTextCharacterBoundary() async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-plaintext-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let previews = PreviewLoader(
            library: Library(database: database, store: ContentStore(paths: AppPaths(root: root))))

        // 1. 超长单段 UTF-8 保留首尾空行与超过 10 万字全文。
        let raw = "\n\n  " + String(repeating: "a", count: 105_000) + "  \n"
        let trimmed = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100_000))
        let longItem = try database.saveClipboardItem(
            Item(zone: .clipboard, kind: .text, title: "Long raw text", searchText: trimmed),
            representations: [
                .init(itemIndex: 0, type: NSPasteboard.PasteboardType.string.rawValue, data: Data(raw.utf8))
            ])
        let loaded = PreviewLoader.loadPlainText(for: longItem, in: database)
        expect(loaded.count == raw.count && loaded == raw, "原始纯文本应保留超过 10 万字符和首尾空行")

        // 2. 多段剪贴板条目（多个 itemIndex）应合并全部段落，不丢第二项。
        let multiItem = try database.saveClipboardItem(
            Item(zone: .clipboard, kind: .text, title: "会议", searchText: "会议"),
            representations: [
                .init(itemIndex: 0, type: "public.html", data: Data("<b>会议</b>".utf8)),
                .init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("会议".utf8)),
                .init(itemIndex: 1, type: "public.utf8-plain-text", data: Data("第二项".utf8)),
            ])
        expect(PreviewLoader.loadPlainText(for: multiItem, in: database) == "会议\n第二项", "多段剪贴板条目应返回全部 itemIndex 的文本")

        // 3. 仅有 RTF 的旧记录应从 RTF 恢复原始文本，并按 Swift 字符（而非 UTF-16 单元）截断 emoji。
        let emojiText = "\n" + String(repeating: "🙂", count: 15_000) + "\n"
        let rtfSource = NSAttributedString(string: emojiText, attributes: [.font: NSFont.systemFont(ofSize: 15)])
        let rtfData = rtfSource.rtf(from: NSRange(location: 0, length: rtfSource.length), documentAttributes: [:])!
        let rtfItem = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Emoji RTF", searchText: "trimmed"),
            representations: [.init(itemIndex: 0, type: "public.rtf", data: rtfData)])
        expect(
            PreviewLoader.loadPlainText(for: rtfItem, in: database) == emojiText,
            "仅保存 RTF 时应恢复原始富文本文字，不回退到裁剪后的 searchText")
        let rendered = await previews.richText(for: rtfItem, size: 15, limit: 20_000)
        expect(
            rendered.map { String($0.characters).count } == emojiText.count,
            "15,000 个 emoji 在 20,000 字符上限内必须完整渲染，不按 UTF-16 截成 10,000 个")

        // 4. 仅保存 HTML 时保留 <pre> 首尾空格与制表符，普通段落不产生多余尾随换行。
        let preHTML = "<pre>  A\nB  </pre>"
        let htmlItem = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Pre HTML", searchText: "A\nB"),
            representations: [.init(itemIndex: 0, type: "public.html", data: Data(preHTML.utf8))])
        let htmlLoaded = PreviewLoader.loadPlainText(for: htmlItem, in: database)
        expect(htmlLoaded == "  A\nB  ", "仅存 HTML 时应保留 <pre> 首尾空白（实测 \(htmlLoaded.debugDescription)）")
        let tabHTML = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Tab HTML", searchText: "A B"),
            representations: [.init(itemIndex: 0, type: "public.html", data: Data("<pre>A\tB</pre>".utf8))])
        expect(PreviewLoader.loadPlainText(for: tabHTML, in: database) == "A\tB", "<pre> 中的制表符不能被展开为空格")
        let paraHTML = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Hello", searchText: "Hello"),
            representations: [.init(itemIndex: 0, type: "public.html", data: Data("<p>Hello</p>".utf8))])
        expect(PreviewLoader.loadPlainText(for: paraHTML, in: database) == "Hello", "<p>Hello</p> 不应多出尾随换行")
        let commentPre = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Comment Pre", searchText: "A\nB"),
            representations: [.init(itemIndex: 0, type: "public.html", data: Data("<pre>A<!-- note -->\nB</pre>".utf8))]
        )
        expect(PreviewLoader.loadPlainText(for: commentPre, in: database) == "A\nB", "<pre> 中注释后的换行不得丢失")
        let codePre = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Code Pre", searchText: "if x < 10:"),
            representations: [
                .init(itemIndex: 0, type: "public.html", data: Data("<pre>if x < 10:\n\treturn x</pre>".utf8))
            ])
        expect(
            PreviewLoader.loadPlainText(for: codePre, in: database) == "if x < 10:\n\treturn x",
            "<pre> 中含比较符 < 时仍应保留后续 Tab")
        let singleCell = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Table", searchText: "A"),
            representations: [
                .init(itemIndex: 0, type: "public.html", data: Data("<table><tr><td>A</td></tr></table>".utf8))
            ])
        expect(PreviewLoader.loadPlainText(for: singleCell, in: database) == "A", "单单元格 HTML 表格不应多出空格或制表符")
        let sparseTable = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Sparse Table", searchText: "A C"),
            representations: [
                .init(
                    itemIndex: 0, type: "public.html",
                    data: Data(
                        "<table><tr><td><b>A</b> <i>B</i></td><td><p></p></td><td>C</td></tr></table>".utf8))
            ])
        expect(PreviewLoader.loadPlainText(for: sparseTable, in: database) == "A B\t\tC", "含行内格式与空段落单元格的表格不能拆成两行")
        let nbspTable = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "NBSP Table", searchText: "A 2x C"),
            representations: [
                .init(
                    itemIndex: 0, type: "public.html",
                    data: Data("<table><tr><td>A</td><td>&nbsp;<b>2</b>x</td><td>C</td></tr></table>".utf8))
            ])
        expect(PreviewLoader.loadPlainText(for: nbspTable, in: database) == "A\t\u{00A0}2x\tC", "单元格内显式 &nbsp; 不得丢失")
        let brEmptyParagraphTable = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "BR Table", searchText: "A C"),
            representations: [
                .init(
                    itemIndex: 0, type: "public.html",
                    data: Data("<table><tr><td>A<br><p></p></td><td>C</td></tr></table>".utf8))
            ])
        expect(
            PreviewLoader.loadPlainText(for: brEmptyParagraphTable, in: database) == "A\n\tC",
            "单元格中 <br> 后跟空段落时不得误删显式换行")
        let crlfPre = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "CRLF Pre", searchText: "A\nB"),
            representations: [
                .init(itemIndex: 0, type: "public.html", data: Data("<pre>A<!-- note -->\r\nB</pre>".utf8))
            ])
        let crlfLoaded = PreviewLoader.loadPlainText(for: crlfPre, in: database)
        expect(crlfLoaded == "A\nB" || crlfLoaded == "A\r\nB", "CRLF 注释后的换行不得粘连成 AB（实测 \(crlfLoaded.debugDescription)）")

        // 5. 原生 public.url 附带无 BOM 原生 UTF-16 或外部大端 UTF-16 走合并全文预览；附带图片仍保留网页卡片。
        let nativeUTF16Note = "Hello".data(using: .utf16LittleEndian)!
        let multiLink = try database.saveClipboardItem(
            Item(zone: .clipboard, kind: .link, title: "https://example.com", searchText: "https://example.com"),
            representations: [
                .init(itemIndex: 0, type: "public.url", data: Data("https://example.com".utf8)),
                .init(itemIndex: 1, type: "public.utf16-plain-text", data: nativeUTF16Note),
            ])
        expect(await previews.hasMultipleTextSegments(for: multiLink), "public.url 加 UTF-16 说明应识别为多段文字")
        expect(
            PreviewLoader.loadPlainText(for: multiLink, in: database) == "https://example.com\nHello",
            "无 BOM 原生 UTF-16 应按本机字节序正确解码并与 public.url 合并")
        let externalUTF16Note = "Hello".data(using: .utf16BigEndian)!
        let externalLink = try database.saveClipboardItem(
            Item(zone: .clipboard, kind: .link, title: "https://example.net", searchText: "https://example.net"),
            representations: [
                .init(itemIndex: 0, type: "public.url", data: Data("https://example.net".utf8)),
                .init(itemIndex: 1, type: "public.utf16-external-plain-text", data: externalUTF16Note),
            ])
        expect(
            PreviewLoader.loadPlainText(for: externalLink, in: database) == "https://example.net\nHello",
            "无 BOM 外部 UTF-16 应按大端序正确解码")
        let linkWithImage = try database.saveClipboardItem(
            Item(zone: .clipboard, kind: .link, title: "https://example.org", searchText: "https://example.org"),
            representations: [
                .init(itemIndex: 0, type: "public.url", data: Data("https://example.org".utf8)),
                .init(itemIndex: 1, type: "public.png", data: Data([0x89, 0x50, 0x4E, 0x47])),
            ])
        expect(
            !(await previews.hasMultipleTextSegments(for: linkWithImage)),
            "public.url 附带 PNG 图片不应误判为多段文字，需保留网页卡片")

        // 6. 已删除条目的旧整数 rowID 被新条目复用时，按稳定 UUID 查询绝不能读到新条目的正文。
        let reuseDB = try AppDatabase.inMemory()
        let oldItem = try reuseDB.saveClipboardItem(
            Item(zone: .clipboard, kind: .text, title: "Old", searchText: "OLD STALE TEXT"),
            representations: [.init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("OLD STALE TEXT".utf8))])
        try reuseDB.deletePermanently([oldItem.id])
        let newItem = try reuseDB.saveClipboardItem(
            Item(zone: .clipboard, kind: .text, title: "New", searchText: "NEW REUSED ROWID TEXT"),
            representations: [
                .init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("NEW REUSED ROWID TEXT".utf8))
            ])
        expect(newItem.rowID == oldItem.rowID, "新条目在删除后应复用了旧整数 rowID")
        expect(
            PreviewLoader.loadPlainText(for: oldItem, in: reuseDB) == "OLD STALE TEXT",
            "旧条目持有被新条目复用的 rowID 时，不得读到新条目的剪贴板内容")
    }

    /// U-07：验证最窄窗口下（146 pt 可用宽、10,000 项选中）最近删除页的选中操作栏不会溢出。
    private static func verifyNarrowSelectionActionBarFits() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        for i in 0..<10_000 {
            var item = Item(zone: .library, kind: .text, title: "Deleted \(i)")
            item.deletedAt = .now
            _ = try fixture.database.insert(item)
        }
        model.section = .recentlyDeleted
        model.isWindowOpen = true
        for _ in 0..<50 { model.showMore() }
        let observeTask = Task {
            if let request = model.request {
                await model.observe(request)
            }
        }
        defer { observeTask.cancel() }
        await eventually("最近删除页加载全部 10,000 条记录") {
            model.result.rows.count == 10_000
        }
        model.selectAll()
        expect(model.selectedItems.count == 10_000, "已选中 10,000 条最近删除记录")

        var measuredWidth: CGFloat = 0
        let root = ZStack {
            SelectionActionBar(model: model)
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
                    measuredWidth = width
                }
        }
        .frame(width: 146, height: 60)
        let hosting = NSHostingView(rootView: root)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 146, height: 60),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer {
            window.close()
            window.contentView = nil
        }
        window.orderFront(nil)
        await eventually("146 pt 窄栏下选中 10,000 项时操作栏完成布局且不溢出") {
            hosting.layoutSubtreeIfNeeded()
            return measuredWidth > 0 && measuredWidth <= 146
        }
    }

    private final class Fixture {
        let root = URL.temporaryDirectory.appending(path: "wdrop-storage-idle-\(UUID())")
        let database: AppDatabase
        let model: ManagementModel
        let items: [Item]

        init() throws {
            database = try AppDatabase.inMemory()
            let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
            let previews = PreviewLoader(library: library)
            let actions = ItemActions(
                library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController(),
                pasteboard: NSPasteboard.withUniqueName())
            model = ManagementModel(
                library: library, collections: CollectionList(database: database), actions: actions, previews: previews)
            model.section = .settings(.storage)
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            memset(bitmap.bitmapData!, 255, bitmap.bytesPerRow * bitmap.pixelsHigh)
            let png = bitmap.representation(using: .png, properties: [:])!
            let database = database
            items = try (0..<10).map { index in
                try database.saveClipboardItem(
                    Item(zone: .clipboard, kind: .image, title: "Generated storage image \(index)"),
                    representations: [.init(itemIndex: 0, type: "public.png", data: png)])
            }
        }

        isolated deinit { try? FileManager.default.removeItem(at: root) }

        func imageReferences() async -> [WeakImage] {
            var references: [WeakImage] = []
            for item in items {
                references.append(WeakImage(await model.previews.image(for: item, maximumPixelSize: 64)?.image))
            }
            return references
        }
    }

    private final class WeakImage {
        weak var value: NSImage?
        init(_ value: NSImage?) { self.value = value }
    }

    private static func settle(_ hosting: NSView) async {
        for _ in 0..<8 {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private static func eventually(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<200 {
            if predicate() {
                checks += 1
                return
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        fail(message)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
        checks += 1
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}
