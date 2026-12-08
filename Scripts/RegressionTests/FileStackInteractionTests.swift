import AppKit
import Capture
import Core
import GRDB
import Storage
import SwiftUI
import Vision

/// SH-20、ST-13：真实卡片视图、点击、拖出写入及删除撤销；仅使用专用剪贴板和临时文件。
@main
enum FileStackInteractionTests {
    private static var checks = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            do {
                Preferences.registerDefaults()
                UserDefaults.standard.setVolatileDomain(
                    [
                        Preferences.Key.sheetHidesAfterDrag: false,
                        Preferences.Key.shelfRemovesDraggedItems: true,
                    ], forName: UserDefaults.argumentDomain)
                try await verifyStack(zone: .library)
                try await verifyStack(zone: .shelf)
                for size in CardSize.allCases { try await verifyBackButtonAfterScrolling(size) }
                try await verifyPinUndoAndCleanup(interleaving: false)
                try await verifyPinUndoAndCleanup(interleaving: true)
                try await verifyPinUndoAndCleanup(interleaving: false, convertParent: true)
                print("PASS: \(checks) file stack interaction regressions")
                app.terminate(nil)
            } catch { fail("文件堆交互回归失败：\(error)") }
        }
        app.run()
    }

    private static func verifyStack(zone: Zone) async throws {
        let root = URL.temporaryDirectory.appending(path: "wdrop-stack-ui-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sources = try ["FIRST-MEMBER.txt", "SECOND-MEMBER.txt"].map { name in
            let url = root.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let database = try AppDatabase.inMemory()
        let library = Library(
            database: database, store: ContentStore(paths: AppPaths(root: root.appending(path: "store"))))
        let stack = try library.addFiles(sources, to: zone, as: zone == .shelf ? .reference : .copy)
        let files = try library.files(in: stack)
        let other = try database.insert(Item(zone: zone, kind: .text, title: "OTHER", searchText: "OTHER"))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let collections = CollectionList(database: database)
        let controller = SheetController(
            library: library,
            recorder: ClipboardRecorder(database: database, pasteboard: pasteboard, ownBundleID: "test.stack"),
            collections: collections, toast: ToastController(), confirmation: ConfirmationController(),
            environment: .init(pasteboard: pasteboard), onOpenSettings: {}, onOpenManager: {})
        // 单独承载这一行，避免控制器自带的隐藏 Sheet 视图同时观察不同标签、覆盖测试选择。
        let cards = SheetCards(library: library)
        cards.perform = controller.perform
        let tab: SheetModel.Tab = zone == .shelf ? .shelf : .library
        let observation = Task { await cards.observe(.init(tab: tab, libraryView: .all, query: "")) }
        defer {
            observation.cancel()
            cards.collapseStack()
            controller.toast.dismiss()
        }
        await eventually("顶层卡片加载") { cards.items.count == 2 }

        cards.select(other.id)
        cards.click(stack.id, modifiers: .command)
        expect(cards.expandedStack == nil && cards.selectedIDs == [other.id, stack.id], "⌘ 点击整堆保持原有多选")
        let whole = try controller.pasteboardWriters(for: stack)
        expect(whole.export.urls.count == 2, "未展开时整堆仍可拖出")

        let host = NSHostingView(
            rootView: CardRow(
                cards: cards, isCommandHeld: false, tab: tab, libraryView: .all, collections: collections
            )
            .background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: CGRect(x: 80, y: 160, width: 920, height: 280),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        await eventually("整堆卡片实际布局") { cards.cardFrames[stack.id]?.width ?? 0 > 100 }
        try await click(stack.id, cards: cards, host: host, window: window)
        await eventually("点击整堆后展开子卡片") { cards.expandedStack?.id == stack.id && cards.displayedItems.count == 2 }
        await eventually("子卡片显示独立文件名") {
            let text = visibleText(host)
            return text.contains("FIRST-MEMBER.txt") && text.contains("SECOND-MEMBER.txt") && !text.contains("OTHER")
        }
        await eventually("顶层卡片退出动画结束，拖拽命中区域只包含子卡片") {
            Set(cards.cardFrames.keys) == Set(files.map(\.id))
        }
        try saveImage(host, named: "stack-\(zone.rawValue)")
        expect(cards.selectedItem?.id == files[0].id, "展开后选择第一个成员，键盘作用于子卡片")
        cards.moveSelection(by: 1, extending: true)
        expect(cards.selectedIDs == files.map(\.id), "子卡片可用方向键扩展多选")
        cards.select(files[0].id)
        await eventually("子卡片有独立拖拽命中区域") { cards.cardFrames[files[0].id]?.width ?? 0 > 100 }
        let frame = cards.cardFrames[files[0].id]!
        expect(cards.item(at: CGPoint(x: frame.midX, y: frame.midY))?.id == files[0].id, "拖拽命中只返回该子文件")
        let prepared = try controller.pasteboardWriters(for: files[0])
        pasteboard.clearContents()
        expect(pasteboard.writeObjects(prepared.writers), "单个成员可写入真实拖拽剪贴板")
        let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        expect(urls == prepared.export.urls && urls.count == 1, "接收端只读取一个正确的文件 URL")
        expect(try String(contentsOf: urls[0], encoding: .utf8) == "FIRST-MEMBER.txt", "接收端读取正确内容")
        if zone == .library {
            expect(!urls[0].path.hasPrefix(library.store.paths.blobs.path), "子文件拖出不暴露库路径")
            let destination = root.appending(path: "received.txt")
            try FileManager.default.moveItem(at: urls[0], to: destination)
            expect(
                try String(contentsOf: library.currentURL(of: files[0])!, encoding: .utf8) == "FIRST-MEMBER.txt",
                "接收端移动导出文件后库内副本仍完整")
            controller.dragOutDidFinish([prepared.export], takesOut: false)
            expect(try library.files(in: stack).count == 2, "普通拖出不会从库移除成员")
            controller.perform(.delete([files[0]]))
        } else {
            expect(urls[0].resolvingSymlinksInPath() == sources[0].resolvingSymlinksInPath(), "引用交出原文件")
            controller.dragOutDidFinish([prepared.export], takesOut: false)
        }
        await eventually("移除后子卡片和选择及时更新") {
            cards.displayedItems.map(\.id) == [files[1].id] && cards.selectedItem?.id == files[1].id
        }
        expect(try library.files(in: stack).map(\.id) == [files[1].id], "操作只移除选中的成员")
        if zone == .library {
            expect(try database.recentlyDeletedItems().map(\.id) == [files[0].id], "库成员可在最近删除中独立找到")
        }
        controller.actions.undoAction?()
        await eventually("撤销恢复子卡片") { cards.displayedItems.map(\.id) == files.map(\.id) }
        expect(try library.files(in: stack).map(\.id) == files.map(\.id), "撤销恢复原堆关系")
        for (source, file) in zip(sources, files) {
            expect(try String(contentsOf: source, encoding: .utf8) == file.title, "原文件始终保持完整")
        }
        cards.collapseStack()
        expect(cards.selectedItem?.id == stack.id && cards.displayedItems.count == 2, "返回时选中整堆，恢复顶层列表")
        expect(try controller.pasteboardWriters(for: stack).export.urls.count == 2, "展开与撤销后整堆拖出仍正常")
    }

    private static func click(_ id: Item.ID, cards: SheetCards, host: NSView, window: NSWindow) async throws {
        guard let frame = cards.cardFrames[id] else { fail("找不到卡片位置") }
        let point = host.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0)!
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    /// ST-11、ST-13、D-12：真实撤销回调与后台清理并发时，不能暴露脱离分组的过期副本。
    private static func verifyPinUndoAndCleanup(interleaving: Bool, convertParent: Bool = false) async throws {
        UserDefaults.standard.setVolatileDomain(
            [Preferences.Key.pinConvertsReferences: true], forName: UserDefaults.argumentDomain)
        let root = URL.temporaryDirectory.appending(path: "wdrop-undo-cleanup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sources = try ["member.txt", "remaining.txt"].map { name in
            let url = root.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let now = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        let database = try AppDatabase.open(at: root.appending(path: "library.sqlite"))
        let library = Library(
            database: database, store: ContentStore(paths: AppPaths(root: root.appending(path: "store"))))
        let stack = try library.addFiles(
            sources, to: .shelf, as: convertParent ? .reference : .copy, at: now.addingTimeInterval(-4 * 86_400))
        let member = try library.files(in: stack)[0]
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController(),
            pasteboard: pasteboard)
        actions.perform(.pin([member]))
        await eventually("钉住成员后提供撤销") { actions.undoAction != nil }
        expect(try database.item(id: member.id)?.zone == .library, "成员已钉住到库")
        let blob = library.currentURL(of: try database.item(id: member.id)!)!
        // 样本原件被用户删除后，库副本是唯一内容；复制剩余堆不会清除钉住的 CmdZ 撤销回调。
        try FileManager.default.removeItem(at: sources[0])
        if convertParent {
            actions.perform(.convertToCopy(stack))
            await eventually("钉住期间剩余父堆也转换为副本") { (try? database.item(id: stack.id)?.storage) == .copy }
        }
        actions.perform(.copy([stack]))
        guard let undo = actions.undoAction else { fail("普通复制不能清除先前钉住的撤销回调") }
        expect(try database.item(id: stack.id)!.lastUsedAt >= now, "复制剩余堆刷新父堆保留期限")

        let gate = CleanupAtUndoCommit(memberRowID: member.rowID!)
        if interleaving {
            try await database.writer.write { db in db.add(transactionObserver: gate) }
            DispatchQueue.global().async {
                guard gate.start.wait(timeout: .now() + 5) == .success else {
                    gate.failure = CocoaError(.userCancelled)
                    gate.finished.signal()
                    return
                }
                gate.queued.signal()
                do { try library.cleanUp(now: now) } catch { gate.failure = error }
                gate.finished.signal()
            }
        }
        actions.undoAction = nil
        undo()
        if interleaving {
            expect(gate.waitUntilFinished(), "后台清理在撤销提交后结束")
            expect(gate.failure == nil, "后台清理执行成功")
        } else {
            try library.cleanUp(now: now)
        }
        expect(try database.item(id: member.id)?.parentRowID == stack.rowID, "撤销和清理后成员仍归属原堆")
        expect(try library.files(in: stack).count == 2, "父堆仍包含两个成员")
        expect(try String(contentsOf: blob, encoding: .utf8) == "member.txt", "唯一库副本没有被过期清理删除")
    }

    /// ST-13：真实 Sheet 横向滚动后，屏幕外的卡片不能覆盖返回按钮的拖拽命中区域。
    private static func verifyBackButtonAfterScrolling(_ size: CardSize) async throws {
        UserDefaults.standard.setVolatileDomain(
            [Preferences.Key.sheetCardSize: size.rawValue, Preferences.Key.sheetHidesAfterDrag: false],
            forName: UserDefaults.argumentDomain)
        let root = URL.temporaryDirectory.appending(path: "wdrop-stack-scroll-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sources = try (1...18).map { index in
            let url = root.appending(path: "MEMBER-\(index).txt")
            try Data("member \(index)".utf8).write(to: url)
            return url
        }
        let library = Library(
            database: try AppDatabase.inMemory(),
            store: ContentStore(paths: AppPaths(root: root.appending(path: "store"))))
        let stack = try library.addFiles(sources, to: .library, as: .reference)
        let members = try library.files(in: stack)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let controller = SheetController(
            library: library,
            recorder: ClipboardRecorder(database: library.database, pasteboard: pasteboard, ownBundleID: "test.stack"),
            collections: CollectionList(database: library.database), toast: ToastController(),
            confirmation: ConfirmationController(), environment: .init(pasteboard: pasteboard),
            onOpenSettings: {}, onOpenManager: {})
        defer {
            controller.hide()
            controller.toast.dismiss()
        }
        controller.toggle(.library)
        let cards = controller.cards
        await eventually("\(size)：完整 Sheet 加载整堆") { (cards.cardFrames[stack.id]?.width ?? 0) > 100 }
        try await Task.sleep(for: .milliseconds(350))
        let container = controller.panel.contentView!
        try await click(stack.id, cards: cards, host: container, window: controller.panel)
        await eventually("\(size)：点击展开 18 个成员") {
            cards.expandedStack?.id == stack.id && cards.displayedItems.count == 18
                && cards.cardFrames[members[0].id] != nil
        }
        try await Task.sleep(for: .milliseconds(350))
        guard let scroll = scrollView(in: container) else { fail("找不到卡片滚动容器") }
        scroll.contentView.scroll(to: CGPoint(x: 100, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(350))
        let firstFrame = cards.cardFrames[members[0].id]!
        let backPoint = CGPoint(x: 30, y: firstFrame.midY)
        expect(firstFrame.contains(backPoint), "\(size)：复现滚出视野的成员与返回按钮坐标重叠")
        expect(cards.item(at: backPoint) == nil, "\(size)：返回按钮不能命中隐藏成员")
        _ = controller.handleMouse(mouse(.leftMouseDown, at: backPoint, controller: controller))
        expect(controller.pendingDrag == nil, "\(size)：返回按钮不准备文件拖拽")
        let moved = CGPoint(x: backPoint.x + 10, y: backPoint.y)
        let consumed = controller.handleMouse(mouse(.leftMouseDragged, at: moved, controller: controller))
        expect(!consumed && controller.draggedItems.isEmpty, "\(size)：返回按钮上移动鼠标不会启动拖拽")
        _ = controller.handleMouse(mouse(.leftMouseUp, at: moved, controller: controller))

        let visible = cards.cardFrames[members[1].id]!
        let visiblePoint = CGPoint(x: visible.midX, y: visible.midY)
        expect(cards.item(at: visiblePoint)?.id == members[1].id, "\(size)：可见成员仍正确命中")
        _ = controller.handleMouse(mouse(.leftMouseDown, at: visiblePoint, controller: controller))
        expect(controller.pendingDrag?.0.id == members[1].id, "\(size)：可见成员仍可准备拖拽")
        _ = controller.handleMouse(mouse(.leftMouseUp, at: visiblePoint, controller: controller))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            controller.panel.sendEvent(mouse(type, at: backPoint, controller: controller))
            try await Task.sleep(for: .milliseconds(30))
        }
        await eventually("\(size)：返回按钮正常回到整堆") { cards.expandedStack == nil && controller.isShown }
        await eventually("\(size)：返回后仍选中原堆") { cards.selectedItem?.id == stack.id }
        expect(try controller.pasteboardWriters(for: stack).export.urls.count == 18, "\(size)：整堆文件保持完整")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, controller: SheetController) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: controller.panel.contentView!.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: controller.panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }

    private static func visibleText(_ view: NSView) -> String {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined() ?? ""
    }

    private static func saveImage(_ view: NSView, named name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["WDROP_TEST_ARTIFACTS"] else { return }
        let directory = URL(filePath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fail("无法记录界面") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appending(path: "\(name).png"))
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

/// 只控制提交时序，不改数据：在区域写入提交前，让正常清理排到数据库写队列中。
nonisolated private final class CleanupAtUndoCommit: TransactionObserver, @unchecked Sendable {
    let start = DispatchSemaphore(value: 0)
    let queued = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    // 观察器状态只在数据库写队列访问；failure 由工作线程写，finished 同步后再读。
    var failure: (any Error)?
    private var fired = false
    private var sawChange = false
    private let memberRowID: Int64

    init(memberRowID: Int64) { self.memberRowID = memberRowID }

    func observes(eventsOfKind kind: DatabaseEventKind) -> Bool {
        switch kind {
        case .update(let table, let columns): table == "item" && columns == ["zone"]
        default: false
        }
    }

    func databaseDidChange(with event: DatabaseEvent) {
        if event.rowID == memberRowID { sawChange = true }
    }

    func databaseWillCommit() throws {
        guard sawChange && !fired else { return }
        fired = true
        start.signal()
        guard queued.wait(timeout: .now() + 3) == .success else { throw CocoaError(.userCancelled) }
        // 后台线程已经开始调用清理，给它时间排入写队列，旧实现的下一次事务就会排在清理之后。
        Thread.sleep(forTimeInterval: 0.05)
    }

    func waitUntilFinished() -> Bool { finished.wait(timeout: .now() + 5) == .success }
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
}
