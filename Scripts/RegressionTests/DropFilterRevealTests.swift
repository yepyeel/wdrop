import AppKit
import Capture
import Core
import GRDB
import Storage

/// SH-46、SH-11：真实投放回调与数据库观察；成功后新条目可见，普通重开与取消投放保留条件。
@main
enum DropFilterRevealTests {
    private static var checks = 0

    private final class Fixture {
        let root = URL.temporaryDirectory.appending(path: "wdrop-drop-filter-\(UUID())")
        let pasteboard = NSPasteboard.withUniqueName()
        let database: AppDatabase
        let sheet: SheetController

        init() throws {
            database = try AppDatabase.inMemory()
            let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
            sheet = SheetController(
                library: library,
                recorder: ClipboardRecorder(
                    database: database, pasteboard: pasteboard, ownBundleID: "test.drop-filter"),
                collections: CollectionList(database: database), toast: ToastController(),
                confirmation: ConfirmationController(), environment: .init(pasteboard: pasteboard),
                onOpenSettings: {}, onOpenManager: {})
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.setColor(.red, atX: 0, y: 0)
            let file = root.appending(path: "photo.png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: file)
            expect(pasteboard.writeObjects([file as NSURL]), "专用剪贴板接受测试图片")
        }

        func present(tab: SheetModel.Tab, query: String = "invoice", filtered: Bool = true) {
            UserDefaults.standard.setVolatileDomain(
                [
                    Preferences.Key.sheetDefaultTab: "lastUsed",
                    Preferences.Key.sheetLastTab: tab.rawValue,
                    Preferences.Key.sheetHidesAfterShakeDrop: false,
                ], forName: UserDefaults.argumentDomain)
            sheet.model.select(tab)
            sheet.model.query = query
            if filtered {
                sheet.cards.filterSelection = .init(
                    kind: .text, storage: .copy, sourceApp: "test.unrelated", category: "finance", time: .today)
            }
            sheet.showForDrop(from: pasteboard)
            expect(sheet.isShown && sheet.drop.isActive, "晃动唤出进入投放态")
        }

        func performDrop(to target: DropModel.Target?) -> Bool {
            sheet.drop.targetFrames = target.map { [$0: CGRect(x: 0, y: 0, width: 80, height: 80)] } ?? [:]
            let container = sheet.panel.contentView as! SheetContainerView
            return container.onPerformDrop(DraggingInfo(pasteboard: pasteboard), CGPoint(x: 40, y: 40))
        }

        func cleanUp() {
            sheet.hide()
            sheet.panel.orderOut(nil)
            sheet.toast.dismiss()
            sheet.cards.suspend()
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.removeObject(forKey: Preferences.Key.sheetLastTab)
        }
    }

    /// 只替代系统拖拽会话；剪贴板读取、投放处理、文件保存和卡片查询均用真实实现。
    private final class DraggingInfo: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        init(pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .link, .move] }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        nonisolated var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation = NSDraggingFormation.none
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight = NSSpringLoadingHighlight.none
        func slideDraggedImage(to screenPoint: NSPoint) {}
        nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            do {
                Preferences.registerDefaults()
                try await verifyShelfDrop(from: .clipboard, query: "invoice")
                try await verifyShelfDrop(from: .shelf, query: "")
                try await verifyLibraryDrop(from: .recentlyDeleted, intoCollection: false)
                try await verifyLibraryDrop(from: .collection(UUID()), intoCollection: false)
                try await verifyLibraryDrop(from: .collection(UUID()), intoCollection: true)
                try await verifyReopenAndCancelledDrop()
                try await verifyDropFinishesInSamePresentation(tuckedForDrag: false)
                try await verifyDropFinishesInSamePresentation(tuckedForDrag: true)
                try await verifyDropFinishesAfterAutoHide(from: .library)
                try await verifyDropFinishesAfterAutoHide(from: .clipboard)
                try await verifyDropFinishesAfterAutoHide(from: .library, reopensClipboard: true)
                try await verifyHiddenFinderImportKeepsBrowsingState()
                try await verifyOldDropDoesNotReplaceNewerBrowsingState(keepsOpen: true)
                try await verifyOldDropDoesNotReplaceNewerBrowsingState(keepsOpen: false)
                for fromStatusItem in [false, true] {
                    try await verifyExternalImportKeepsNewerBrowsingState(
                        fromStatusItem: fromStatusItem, startsHidden: false)
                    try await verifyExternalImportKeepsNewerBrowsingState(
                        fromStatusItem: fromStatusItem, startsHidden: true)
                }
                print("PASS: \(checks) drop filter reveal regressions")
                app.terminate(nil)
            } catch { fail("投放筛选回归失败：\(error)") }
        }
        app.run()
    }

    private static func verifyShelfDrop(from tab: SheetModel.Tab, query: String) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var old = Item(
            zone: .shelf, kind: .text, title: "Older note", sourceApp: "test.unrelated",
            createdAt: .now.addingTimeInterval(-60))
        old.category = "finance"
        old = try fixture.database.insert(old)
        fixture.present(tab: tab, query: query)
        if tab == .shelf {
            // 存储方式筛选只匹配文件；文字条目只验证其余筛选与既有选择。
            fixture.sheet.cards.filterSelection.storage = nil
            await eventually("已有条目在旧筛选下可见且选中") {
                fixture.sheet.cards.selectedItem?.id == old.id
            }
        }
        expect(fixture.sheet.model.query == query, "投放完成前保留原搜索")
        expect(!fixture.sheet.cards.filterSelection.isEmpty, "投放完成前保留原筛选")
        expect(fixture.performDrop(to: .shelf), "放入暂存被接收")
        await eventually("文件保存到暂存") { (try? fixture.database.items(in: .shelf).count) == 2 }
        await eventually("成功投放清除旧查询条件") {
            fixture.sheet.model.query.isEmpty && fixture.sheet.cards.filterSelection.isEmpty
        }
        expect(fixture.sheet.model.query.isEmpty, "成功投放清除阻挡新文件的旧搜索")
        expect(fixture.sheet.cards.filterSelection.isEmpty, "成功投放清除同标签的旧筛选")
        expect(fixture.sheet.model.tab == .shelf, "成功投放切到暂存")
        await verifyVisiblePhoto(fixture, zone: .shelf)
    }

    private static func verifyLibraryDrop(from view: SheetModel.LibraryView, intoCollection: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let oldCollection = try fixture.database.createCollection(named: "Old")
        let targetCollection = try fixture.database.createCollection(named: "Target")
        await eventually("集合加载") { fixture.sheet.collections.collections.count == 2 }
        fixture.sheet.model.showLibrary(view == .recentlyDeleted ? view : .collection(oldCollection.id))
        fixture.present(tab: .library)
        expect(
            fixture.sheet.model.libraryView == (view == .recentlyDeleted ? view : .collection(oldCollection.id)),
            "库标签重开保留最近删除或旧集合")
        let target: DropModel.Target = intoCollection ? .collection(targetCollection.id) : .library
        expect(fixture.performDrop(to: target), "库投放被接收")
        await eventually("文件保存到库") { (try? fixture.database.items(in: .library).count) == 1 }
        await eventually("成功库投放清除旧查询条件") {
            fixture.sheet.model.query.isEmpty && fixture.sheet.cards.filterSelection.isEmpty
        }
        expect(fixture.sheet.model.query.isEmpty && fixture.sheet.cards.filterSelection.isEmpty, "库投放清除旧查询条件")
        expect(
            fixture.sheet.model.libraryView == (intoCollection ? .collection(targetCollection.id) : .all),
            "普通库投放回到全部，集合投放定位目标集合")
        await verifyVisiblePhoto(fixture, zone: .library)
    }

    private static func verifyVisiblePhoto(_ fixture: Fixture, zone: Zone) async {
        await eventually("真实卡片查询显示并选中新文件") {
            fixture.sheet.cards.displayedItems.contains { $0.title == "photo.png" && $0.zone == zone }
                && fixture.sheet.cards.selectedItem?.title == "photo.png"
        }
        expect(fixture.sheet.cards.selectedItem?.title == "photo.png", "定位并选择新文件")
        expect(!fixture.sheet.drop.isActive, "投放结束恢复普通卡片状态")
    }

    private static func verifyReopenAndCancelledDrop() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let collection = try fixture.database.createCollection(named: "Retained")
        await eventually("待保留集合加载") { fixture.sheet.collections.collection(id: collection.id) != nil }
        fixture.sheet.model.showLibrary(.collection(collection.id))
        fixture.present(tab: .library)
        let filters = fixture.sheet.cards.filterSelection
        expect(!fixture.performDrop(to: nil), "没有目标的投放不成功")
        expect(
            fixture.sheet.model.query == "invoice" && fixture.sheet.cards.filterSelection == filters
                && fixture.sheet.model.libraryView == .collection(collection.id),
            "取消投放保留搜索、筛选和集合")
        expect(try fixture.database.items(in: .library).isEmpty, "取消投放不保存文件")
        fixture.sheet.hide()
        try await Task.sleep(for: .milliseconds(300))
        fixture.sheet.show()
        expect(
            fixture.sheet.model.query == "invoice" && fixture.sheet.cards.filterSelection == filters
                && fixture.sheet.model.libraryView == .collection(collection.id),
            "普通同标签重开继续保留搜索、筛选和集合")
        expect(!fixture.sheet.model.isSearchFocused, "普通重开仍不抢搜索焦点")
    }

    private static func configureAutoHide(from tab: SheetModel.Tab, reopensClipboard: Bool = false) {
        // 不在 argumentDomain 固定 lastTab，才能检验 hide() 和保存完成后真实写入的落点。
        var overrides = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        overrides.removeValue(forKey: Preferences.Key.sheetLastTab)
        overrides[Preferences.Key.sheetHidesAfterShakeDrop] = true
        overrides[Preferences.Key.sheetDefaultTab] = reopensClipboard ? "clipboard" : "lastUsed"
        UserDefaults.standard.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
        UserDefaults.standard.set(tab.rawValue, forKey: Preferences.Key.sheetLastTab)
    }

    private static func verifyDropFinishesInSamePresentation(tuckedForDrag: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.present(tab: .library)
        let generation = fixture.sheet.presentationGeneration
        let blocker = DatabaseBlocker()
        let hold = blocker.hold(fixture.database)
        defer { blocker.release() }
        await blocker.waitUntilHeld()
        expect(fixture.performDrop(to: .library), "当前会话的慢投放被接收")
        fixture.sheet.dragDidEnd()
        if tuckedForDrag {
            fixture.sheet.tuckForDrag()
            await eventually("拖出时暂时让开") { !fixture.sheet.panel.isVisible }
        }
        expect(fixture.sheet.isShown, "同一次打开或拖出暂时让开仍算打开")
        expect(fixture.sheet.presentationGeneration == generation, "当前会话编号保持不变")
        blocker.release()
        await hold.value
        await eventually("当前会话完成投放后清除旧条件") {
            fixture.sheet.model.query.isEmpty && fixture.sheet.cards.filterSelection.isEmpty
        }
        expect(fixture.sheet.isShown, "当前会话完成后保持打开")
        if tuckedForDrag { fixture.sheet.restoreAfterDrag() }
        await verifyVisiblePhoto(fixture, zone: .library)
    }

    private static func verifyDropFinishesAfterAutoHide(from tab: SheetModel.Tab, reopensClipboard: Bool = false)
        async throws
    {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        if tab == .library { fixture.sheet.model.showLibrary(.recentlyDeleted) }
        fixture.present(tab: tab)
        configureAutoHide(from: tab, reopensClipboard: reopensClipboard)

        // 数据库写队列屏障让保存确定地晚于自动收起；文件很小，不靠机器速度制造竞赛。
        let blocker = DatabaseBlocker()
        let hold = blocker.hold(fixture.database)
        defer { blocker.release() }
        await blocker.waitUntilHeld()
        expect(fixture.performDrop(to: .library), "延迟保存的库投放被接收")
        fixture.sheet.dragDidEnd()
        await eventually("保存仍被屏障阻止时先自动收起") {
            !fixture.sheet.isShown && !fixture.sheet.panel.isVisible
        }
        expect(
            fixture.sheet.model.query == "invoice" && !fixture.sheet.cards.filterSelection.isEmpty,
            "自动收起时尚未完成保存，仍保留旧条件")
        expect(
            UserDefaults.standard.string(forKey: Preferences.Key.sheetLastTab) == tab.rawValue,
            "自动收起先记下原标签")
        let releasesIdleContent = tab == .library && !reopensClipboard
        if releasesIdleContent {
            // 模拟保存超过闲置回收时限；无需真的等待 30 秒。
            fixture.sheet.releaseIdleContent()
            fixture.sheet.cards.previews.releaseIdleCaches()
            expect(fixture.sheet.cards.isSuspended, "慢保存尚未完成时闲置回收暂停列表")
        }

        blocker.release()
        await hold.value
        await eventually("隐藏后保存文件到库") { (try? fixture.database.items(in: .library).count) == 1 }
        await eventually("隐藏期间保存完成后解除旧搜索和筛选") {
            fixture.sheet.model.query.isEmpty && fixture.sheet.cards.filterSelection.isEmpty
        }
        expect(!fixture.sheet.isShown, "延迟投放完成不强制弹出底部栏")
        if releasesIdleContent {
            expect(
                fixture.sheet.cards.isSuspended && fixture.sheet.cards.items.isEmpty,
                "隐藏期间完成保存不恢复已释放列表")
        }
        expect(
            UserDefaults.standard.string(forKey: Preferences.Key.sheetLastTab) == SheetModel.Tab.library.rawValue,
            "延迟投放完成更新上次标签为目标库")
        fixture.sheet.show()
        expect(
            fixture.sheet.model.tab == (reopensClipboard ? .clipboard : .library)
                && fixture.sheet.model.libraryView == .all
                && fixture.sheet.model.query.isEmpty && fixture.sheet.cards.filterSelection.isEmpty,
            "重开遵守默认标签设置且不被旧条件过滤")
        if reopensClipboard {
            expect(
                UserDefaults.standard.string(forKey: Preferences.Key.sheetDefaultTab) == "clipboard",
                "慢投放不修改默认打开剪贴板设置")
            fixture.sheet.model.select(.library)
        }
        await verifyVisiblePhoto(fixture, zone: .library)
    }

    private static func verifyHiddenFinderImportKeepsBrowsingState() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let collection = try fixture.database.createCollection(named: "Retained Finder state")
        await eventually("Finder 导入前集合已加载") { fixture.sheet.collections.collection(id: collection.id) != nil }
        let revision = fixture.sheet.cards.resultsRevision
        fixture.sheet.model.showLibrary(.collection(collection.id))
        await eventually("Finder 导入前完成标签切换") { fixture.sheet.cards.resultsRevision > revision }
        fixture.sheet.model.query = "invoice"
        fixture.sheet.cards.filterSelection = .init(kind: .text, sourceApp: "test.unrelated")
        let filters = fixture.sheet.cards.filterSelection
        UserDefaults.standard.set(SheetModel.Tab.shelf.rawValue, forKey: Preferences.Key.sheetLastTab)
        await fixture.sheet.receiveFinderFiles([fixture.root.appending(path: "photo.png")], to: .library)
        expect(try fixture.database.items(in: .library).count == 1, "隐藏 Finder 导入仍成功保存")
        expect(!fixture.sheet.isShown, "隐藏 Finder 导入不弹出底部栏")
        expect(
            fixture.sheet.model.query == "invoice" && fixture.sheet.cards.filterSelection == filters
                && fixture.sheet.model.libraryView == .collection(collection.id),
            "隐藏 Finder 导入不改变原搜索、筛选和集合")
        expect(
            UserDefaults.standard.string(forKey: Preferences.Key.sheetLastTab) == SheetModel.Tab.shelf.rawValue,
            "隐藏 Finder 导入不改写上次标签")
    }

    private static func verifyOldDropDoesNotReplaceNewerBrowsingState(keepsOpen: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let destination = try fixture.database.createCollection(named: "Original drop target")
        let collection = try fixture.database.createCollection(named: "Later browsing location")
        await eventually("投放目标和后来浏览的集合已加载") {
            fixture.sheet.collections.collection(id: destination.id) != nil
                && fixture.sheet.collections.collection(id: collection.id) != nil
        }
        fixture.present(tab: .library)
        configureAutoHide(from: .library)
        let blocker = DatabaseBlocker()
        let hold = blocker.hold(fixture.database)
        defer { blocker.release() }
        await blocker.waitUntilHeld()
        expect(fixture.performDrop(to: .collection(destination.id)), "旧会话的慢投放被接收")
        fixture.sheet.dragDidEnd()
        await eventually("旧会话先自动收起") { !fixture.sheet.isShown && !fixture.sheet.panel.isVisible }

        fixture.sheet.show()
        fixture.sheet.model.showLibrary(.collection(collection.id))
        fixture.sheet.model.query = "newer-search"
        fixture.sheet.cards.filterSelection = .init(kind: .pdf, sourceApp: "test.newer")
        let filters = fixture.sheet.cards.filterSelection
        if !keepsOpen {
            fixture.sheet.hide()
            await eventually("用户的新浏览会话已经收起") {
                !fixture.sheet.isShown && !fixture.sheet.panel.isVisible
            }
        }
        await eventually("旧投放仍在等待保存") { fixture.sheet.progressToast.occupiedHeight > 0 }
        let visibleWindows = Set(NSApplication.shared.windows.filter(\.isVisible).map(\.windowNumber))
        blocker.release()
        await hold.value
        await eventually("旧会话文件最终保存") { (try? fixture.database.items(in: .library).count) == 1 }
        // 成功提示在 didAdd 中显示；等它出现，确保检查发生在迟到的 didAdd 已执行之后。
        await eventually("迟到投放已执行成功提示") {
            NSApplication.shared.windows.contains { $0.isVisible && !visibleWindows.contains($0.windowNumber) }
        }
        let saved = try fixture.database.items(in: .library)
        expect(
            try fixture.database.collectionIDs(containingAll: saved.map(\.id)).contains(destination.id),
            "旧投放仍完成保存并加入原目标集合")
        expect(
            fixture.sheet.model.query == "newer-search" && fixture.sheet.cards.filterSelection == filters,
            "旧投放完成不能覆盖后来会话的搜索和筛选")
        expect(
            fixture.sheet.model.tab == .library && fixture.sheet.model.libraryView == .collection(collection.id),
            "旧投放完成不能改变后来选择的集合")
        expect(fixture.sheet.isShown == keepsOpen, "旧投放完成不改变后来会话的显示状态")
        if !keepsOpen { fixture.sheet.show() }
        expect(
            fixture.sheet.model.query == "newer-search" && fixture.sheet.cards.filterSelection == filters
                && fixture.sheet.model.libraryView == .collection(collection.id),
            "继续浏览仍保留用户后来设置的条件和集合")
    }

    private static func verifyExternalImportKeepsNewerBrowsingState(fromStatusItem: Bool, startsHidden: Bool)
        async throws
    {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let collection = try fixture.database.createCollection(named: "Later external import browsing")
        await eventually("外部导入测试的集合已加载") { fixture.sheet.collections.collection(id: collection.id) != nil }
        fixture.present(tab: .library)
        fixture.sheet.drop.end()
        if startsHidden {
            fixture.sheet.hide()
            await eventually("外部导入开始前底部栏已收起") { !fixture.sheet.isShown && !fixture.sheet.panel.isVisible }
        }
        let blocker = DatabaseBlocker()
        let hold = blocker.hold(fixture.database)
        defer { blocker.release() }
        await blocker.waitUntilHeld()
        if fromStatusItem {
            expect(fixture.sheet.receiveStatusItemDrop(DraggingInfo(pasteboard: fixture.pasteboard)), "菜单栏投放被接收")
        } else {
            Task {
                await fixture.sheet.receiveFinderFiles([fixture.root.appending(path: "photo.png")], to: .library)
            }
        }
        await eventually("外部导入已开始并等待保存") { fixture.sheet.progressToast.occupiedHeight > 0 }
        if !startsHidden {
            fixture.sheet.hide()
            await eventually("外部导入后原浏览会话已收起") { !fixture.sheet.isShown && !fixture.sheet.panel.isVisible }
        }
        fixture.sheet.show()
        fixture.sheet.model.showLibrary(.collection(collection.id))
        fixture.sheet.model.query = "newer-external-search"
        fixture.sheet.cards.filterSelection = .init(kind: .pdf, sourceApp: "test.newer-external")
        let filters = fixture.sheet.cards.filterSelection
        let visibleWindows = Set(NSApplication.shared.windows.filter(\.isVisible).map(\.windowNumber))
        blocker.release()
        await hold.value
        await eventually("外部导入已执行成功提示") {
            NSApplication.shared.windows.contains { $0.isVisible && !visibleWindows.contains($0.windowNumber) }
        }
        let zone: Zone = fromStatusItem ? .shelf : .library
        expect(try fixture.database.items(in: zone).count == 1, "外部导入仍然完成文件保存")
        expect(fixture.sheet.isShown, "外部导入不关闭后来打开的底部栏")
        expect(
            fixture.sheet.model.query == "newer-external-search" && fixture.sheet.cards.filterSelection == filters,
            "迟到的外部导入不清空后来会话的搜索和筛选")
        expect(
            fixture.sheet.model.tab == .library && fixture.sheet.model.libraryView == .collection(collection.id),
            "迟到的外部导入不改变后来会话的集合")
    }

    private final class DatabaseBlocker: @unchecked Sendable {
        nonisolated private let gate = DispatchSemaphore(value: 0)
        nonisolated private let entered = DispatchSemaphore(value: 0)

        func hold(_ database: AppDatabase) -> Task<Void, Never> {
            Task.detached { [self] in
                database.writer.writeWithoutTransaction { _ in
                    entered.signal()
                    gate.wait()
                }
            }
        }

        func waitUntilHeld() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { [self] in
                    entered.wait()
                    continuation.resume()
                }
            }
        }

        func release() { gate.signal() }
    }

    private static func eventually(_ message: String, _ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail("等待超时：\(message)")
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
