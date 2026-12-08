import AppKit
import Core
import GRDB
import SwiftUI

@testable import Storage

/// ST-26、ST-27：写文字的卡片不能丢用户的内容。用 AppKit 真正处理按键，不读写系统剪贴板。
@main
enum TextEntryTests {
    private static var checks = 0

    private final class Host: ItemActions.Host {
        var screen: NSScreen? { nil }
        var action: ToastController.Action?
        var confirmations = 0
        var textEntries = 0
        var messages = 0

        func showToast(_ message: LocalizedStringKey, systemImage: String, action: ToastController.Action?) {
            self.action = action
            messages += 1
        }
        func withConfirmation<T>(_ body: () async -> T) async -> T {
            confirmations += 1
            return await body()
        }
        func withTextEntry<T>(_ body: () async -> T) async -> T {
            textEntries += 1
            return await body()
        }
        func runModal<T>(_ body: () -> T) -> T { body() }
        func didHandOff() {}
    }

    /// 只记录编辑操作，不碰系统剪贴板。
    private final class RecordingTextView: NSTextView {
        var calls: [String] = []
        private let recordingUndoManager = RecordingUndoManager()

        override func cut(_ sender: Any?) { calls.append("cut") }
        override func copy(_ sender: Any?) { calls.append("copy") }
        override func paste(_ sender: Any?) { calls.append("paste") }
        override func selectAll(_ sender: Any?) { calls.append("selectAll") }
        override var undoManager: UndoManager? {
            recordingUndoManager.onCall = { [weak self] in self?.calls.append($0) }
            return recordingUndoManager
        }
    }

    private final class RecordingUndoManager: UndoManager {
        var onCall: (String) -> Void = { _ in }
        override func undo() { onCall("undo") }
        override func redo() { onCall("redo") }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            await verifyReturnIsANewlineAndCommandReturnSaves()
            await verifyBlankTextCannotBeSaved()
            await verifyEscape()
            await verifyLosingKeyStatusKeepsTheCard()
            await verifyASecondRequestDoesNotReplaceTheCard()
            verifyEditingKeysReachTheTextView()
            do {
                try await verifyClipboardEditingAndPinOrder()
                try await verifyMissingItemKeepsDraft(permanently: true)
                try await verifyMissingItemKeepsDraft(permanently: false)
                try await verifyFailedWriteKeepsDraft()
                try await verifyEditingAcrossHosts()
            } catch {
                fail("修改和钉住失败：\(error)")
            }
            print("PASS: \(checks) text entry regressions")
            app.terminate(nil)
        }
        app.run()
    }

    // MARK: - 卡片

    /// ↩ 在文本框里换行，不能保存；⌘↩ 保存。
    private static func verifyReturnIsANewlineAndCommandReturnSaves() async {
        let controller = TextEntryController()
        let result = await run(controller, name: "  名称  ", text: "第一行") { panel in
            let editor = await textView(in: panel)
            editor.moveToEndOfDocument(nil)
            await press(36, "\r", in: panel)
            expect(panel.isVisible, "↩ 不能关闭卡片")
            expect(editor.string == "第一行\n", "↩ 应该换行")
            editor.insertText("第二行", replacementRange: editor.selectedRange())
            await press(36, "\r", modifiers: .command, in: panel)
        }
        expect(result?.text == "第一行\n第二行", "⌘↩ 应该返回全部文字")
        expect(result?.name == "名称", "名称要去掉首尾空白")
    }

    private static func verifyBlankTextCannotBeSaved() async {
        let controller = TextEntryController()
        let result = await run(controller, text: "") { panel in
            let editor = await textView(in: panel)
            editor.insertText("  \n ", replacementRange: editor.selectedRange())
            await press(36, "\r", modifiers: .command, in: panel)
            expect(panel.isVisible, "只有空白字符时不能保存")
            editor.string = ""
            editor.didChangeText()
            await press(53, "\u{1B}", in: panel)
        }
        expect(result == nil, "放弃时返回 nil")
    }

    /// 没有改动时 Esc 关闭；有改动时不关闭，点「取消」才放弃。
    private static func verifyEscape() async {
        let controller = TextEntryController()
        let untouched = await run(controller, text: "原来的文字") { panel in
            await press(53, "\u{1B}", in: panel)
        }
        expect(untouched == nil, "没有改动时 Esc 关闭卡片")

        let saved = await run(controller, text: "原来的文字") { panel in
            let editor = await textView(in: panel)
            editor.insertText("新的", replacementRange: NSRange(location: 0, length: 0))
            await press(53, "\u{1B}", in: panel)
            expect(panel.isVisible, "有改动时 Esc 不能丢掉内容")
            await press(36, "\r", modifiers: .command, in: panel)
        }
        expect(saved?.text == "新的原来的文字", "Esc 之后内容还在，可以保存")
    }

    /// 点击其他地方时卡片留着：可以去别的窗口复制内容。
    private static func verifyLosingKeyStatusKeepsTheCard() async {
        let other = FloatingPanel()
        other.setFrame(NSRect(x: 0, y: 0, width: 10, height: 10), display: false)
        let controller = TextEntryController()
        let result = await run(controller, text: "写到一半") { panel in
            other.makeKeyAndOrderFront(nil)
            let switched = await waitUntil { other.isKeyWindow && !panel.isKeyWindow }
            expect(switched, "另一个窗口应该成为 key window")
            expect(panel.isVisible, "失去 key 状态时卡片不能关闭")
            panel.makeKeyAndOrderFront(nil)
            _ = await readyCard("回到卡片")
            await press(36, "\r", modifiers: .command, in: panel)
        }
        other.orderOut(nil)
        expect(result?.text == "写到一半", "回到卡片后内容还在")
    }

    /// 已经有一张卡片时，新的请求不能替换它。
    private static func verifyASecondRequestDoesNotReplaceTheCard() async {
        let controller = TextEntryController()
        let result = await run(controller, text: "第一张") { panel in
            let second = await controller.ask(.init(title: "New Text", confirmTitle: "Add", text: "第二张"), on: nil)
            expect(second == nil, "第二次请求返回 nil")
            expect(panel.isVisible, "第一张卡片还在")
            await press(36, "\r", modifiers: .command, in: panel)
        }
        expect(result?.text == "第一张", "第一张卡片的内容不变")
    }

    // MARK: - 修改剪贴板内容和钉住（CB-36、D-90）

    /// 用真实的 ItemActions 和内存数据库走完整流程，不启动 wdrop，也不碰用户的数据。
    private static func verifyClipboardEditingAndPinOrder() async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-text-entry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        func copied(_ text: String, secondsAgo: Double) throws -> Item {
            let item = try database.insert(
                Item(
                    zone: .clipboard, kind: .text, title: text, searchText: text,
                    createdAt: .now.addingTimeInterval(-secondsAgo)),
                representations: [.init(itemIndex: 0, type: "public.utf8-plain-text", data: Data(text.utf8))])
            return try database.item(id: item.id) ?? item
        }
        let older = try copied("较早", secondsAgo: 120)
        let originalText = "较晚\n" + String(repeating: "原来的内容\n", count: 250) + "全文末尾"
        let inserted = try database.insert(
            Item(
                zone: .clipboard, kind: .text, title: "较晚", searchText: originalText,
                createdAt: .now.addingTimeInterval(-60)))
        let newer = try database.item(id: inserted.id) ?? inserted
        let host = Host()
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        actions.host = host

        // 修改剪贴板中的文字：内容和格式都换掉，条目留在原来的位置
        expect(newer.isContentEditable, "剪贴板中的文字可以修改")
        var card = newer
        card.searchText = String(originalText.prefix(ItemRow.textLength))
        actions.perform(.edit(card))
        let (panel, editor) = await readyCard("编辑卡片")
        expect(editor.string == originalText, "打开截短的卡片编辑时仍显示完整原文")
        editor.insertText("改过的", replacementRange: NSRange(location: 0, length: editor.string.count))
        await press(36, "\r", modifiers: .command, in: panel)
        await eventually { host.action != nil }
        var edited = try database.item(id: newer.id)
        expect(edited?.title == "改过的" && edited?.zone == .clipboard, "修改后还在剪贴板中")
        expect(edited?.createdAt == newer.createdAt, "修改不改变条目的位置")
        expect(edited?.contentHash != newer.contentHash, "内容变了，指纹也要变（CB-05）")
        let formats = try edited.map(database.representations(of:)) ?? []
        expect(formats.map(\.data) == [Data("改过的".utf8)], "粘贴出来的是新内容")

        // 撤销修改
        actions.undoAction?()
        edited = try database.item(id: newer.id)
        expect(edited == newer, "撤销后恢复原来的内容")

        // 先钉住较晚复制的，再钉住较早复制的：库按加入的时间排序，不按复制的时间
        host.action = nil
        actions.perform(.pin([newer]))
        await eventually { host.action != nil }
        host.action = nil
        actions.perform(.pin([older]))
        await eventually { host.action != nil }
        try expect(database.items(in: .library).map(\.title) == ["较早", "较晚"], "后钉住的排在前面")
        let pinned = try database.item(id: older.id)
        expect(pinned?.addedAt == older.createdAt, "放进 wdrop 的时间不变（D-46）")
        expect((pinned?.createdAt ?? .distantPast) > newer.createdAt, "卡片显示和排序用钉住的时间")

        // 撤销钉住：回到剪贴板原来的位置
        actions.undoAction?()
        try expect(database.item(id: older.id) == older, "撤销后恢复原来的区域和时间")
        try expect(database.items(in: .library).map(\.title) == ["较晚"], "另一条留在库中")
    }

    /// CB-36：清理或删除发生在编辑期间，保存失败后仍可继续编辑和复制，恢复目标后可重试。
    private static func verifyMissingItemKeepsDraft(permanently: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-missing-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        let original = Item(zone: .clipboard, kind: .text, title: "原文", searchText: "原文")
        let formats: [Representation.Content] = [
            .init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("原文".utf8))
        ]
        let item = try database.insert(original, representations: formats)
        let host = Host()
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        actions.host = host
        actions.perform(.edit(item))
        let (panel, editor) = await readyCard("编辑卡片")
        editor.insertText("不能丢掉的草稿", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))

        if permanently {
            try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 0)
            try expect(database.item(id: item.id) == nil, "自动清理确实移除了编辑目标")
        } else {
            try database.markDeleted([item.id])
        }
        await press(36, "\r", modifiers: .command, in: panel)
        expect(host.messages == 1, "目标丢失时应提示保存失败")
        expect(panel.isVisible, "目标丢失时不能关闭编辑卡片")
        expect(editor.string == "不能丢掉的草稿", "保存失败后仍保留草稿")
        expect(actions.undoAction == nil, "没有保存成功时不能提供成功的撤销操作")
        await press(53, "\u{1B}", in: panel)
        expect(panel.isVisible, "失败后的草稿仍受 Esc 保护")
        editor.insertText("，继续写", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        if permanently {
            try database.insert(original, representations: formats)
        } else {
            try database.restore([item.id])
        }
        await press(36, "\r", modifiers: .command, in: panel)
        expect(!panel.isVisible, "目标恢复后保存成功才关闭")
        try expect(database.item(id: item.id)?.searchText == "不能丢掉的草稿，继续写", "重试保存完整草稿")
        actions.undoAction?()
        try expect(database.item(id: item.id)?.searchText == "原文", "重试成功后仍能撤销")
    }

    /// ST-26：数据库写入失败也不能丢输入，解除错误后重试同一份草稿。
    private static func verifyFailedWriteKeepsDraft() async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-failed-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        let item = try database.insert(Item(zone: .library, kind: .text, title: "原文", searchText: "原文"))
        let host = Host()
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        actions.host = host
        actions.perform(.edit(item))
        let (panel, editor) = await readyCard("编辑卡片")
        editor.insertText("待重试的文字", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_edit BEFORE UPDATE OF searchText ON item BEGIN
                        SELECT RAISE(FAIL, 'injected edit failure');
                    END;
                    """)
        }
        await press(36, "\r", modifiers: .command, in: panel)
        expect(host.messages == 1 && panel.isVisible, "写入失败时提示错误并保留卡片")
        expect(editor.string == "待重试的文字", "写入失败不清除输入")
        try expect(database.item(id: item.id)?.searchText == "原文", "失败不能部分修改条目")
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_edit") }
        await press(36, "\r", modifiers: .command, in: panel)
        expect(!panel.isVisible, "重试成功后关闭卡片")
        try expect(database.item(id: item.id)?.searchText == "待重试的文字", "重试保存原来输入的文字")
    }

    /// D-89：Sheet 与管理窗口的两个 ItemActions 必须共享编辑会话，第二个入口不能覆盖草稿。
    private static func verifyEditingAcrossHosts() async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-shared-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        let item = try database.insert(Item(zone: .library, kind: .text, title: "原文", searchText: "原文"))
        let firstHost = Host()
        let secondHost = Host()
        let first = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        let second = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        first.host = firstHost
        second.host = secondHost
        first.perform(.edit(item))
        let (panel, editor) = await readyCard("编辑卡片")
        editor.insertText("第一份修改", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        second.perform(.edit(item))
        // 第二个入口不应有任何可见的变化，只能观察一段时间
        await observe()
        let afterSecond = await readyCard("第二个入口之后").panel
        expect(afterSecond === panel, "另一个入口只能把现有卡片拿到前面")
        expect(editor.string == "第一份修改", "另一个入口不能替换草稿")
        expect(firstHost.textEntries == 1 && firstHost.confirmations == 0, "编辑卡片不进入挡住 Sheet 收起的确认流程（D-89）")
        expect(secondHost.textEntries == 0, "第二个入口不进入会抢回焦点的编辑流程")
        let newItem = await second.newText(in: nil)
        expect(newItem == nil, "新建文本也不能打开第二张卡片")
        let afterNewText = await readyCard("新建文本之后").panel
        expect(afterNewText === panel, "新建文本之后仍是原来的卡片")
        await press(36, "\r", modifiers: .command, in: panel)
        try expect(database.item(id: item.id)?.searchText == "第一份修改", "只保存现有草稿")
        expect(first.undoAction != nil && second.undoAction == nil, "只有实际保存的一方拥有撤销操作")

        // 会话结束后，另一个入口必须重新读取最新内容，撤销只回退这一次修改。
        second.perform(.edit(item))
        let (nextPanel, nextEditor) = await readyCard("再次编辑")
        expect(nextEditor.string == "第一份修改", "第二次编辑使用最新正文")
        nextEditor.insertText("第二份修改", replacementRange: NSRange(location: 0, length: nextEditor.string.utf16.count))
        await press(36, "\r", modifiers: .command, in: nextPanel)
        try expect(database.item(id: item.id)?.searchText == "第二份修改", "结束上一会话后可继续编辑")
        second.undoAction?()
        try expect(database.item(id: item.id)?.searchText == "第一份修改", "撤销保留先前入口已保存的修改")
    }

    private static func eventually(_ condition: () -> Bool) async {
        _ = await waitUntil(condition)
    }

    // MARK: - 编辑按键

    /// wdrop 没有主菜单，这些按键要由卡片转发给文本框（D-58、ST-26）。
    private static func verifyEditingKeysReachTheTextView() {
        let window = FloatingPanel()
        let editor = RecordingTextView()
        window.contentView = editor
        window.makeFirstResponder(editor)
        let keys: [(String, NSEvent.ModifierFlags, String)] = [
            ("x", .command, "cut"), ("c", .command, "copy"), ("v", .command, "paste"), ("a", .command, "selectAll"),
            ("z", .command, "undo"), ("z", [.command, .shift], "redo"),
        ]
        for (key, modifiers, call) in keys {
            editor.calls = []
            expect(TextEditingKeys.perform(event(key, modifiers), in: window), "⌘\(key) 应该被处理")
            expect(editor.calls == [call], "⌘\(key) 应该调用 \(call)，实际是 \(editor.calls)")
        }
        // 其他按键交给文本框自己处理
        editor.calls = []
        expect(!TextEditingKeys.perform(event("b", .command), in: window), "⌘B 不处理")
        expect(!TextEditingKeys.perform(event("v", []), in: window), "没有 ⌘ 时是普通输入")
        expect(editor.calls.isEmpty, "不处理的按键不调用编辑操作")
    }

    private static func event(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
    }

    // MARK: - 工具

    /// 打开卡片，执行 `body`，返回卡片的结果。`body` 结束时卡片应该已经关闭。
    private static func run(
        _ controller: TextEntryController, name: String = "", text: String,
        _ body: @escaping (NSPanel) async -> Void
    ) async -> TextEntryController.Result? {
        let content = TextEntryController.Content(title: "Edit", confirmTitle: "Save", name: name, text: text)
        async let result = controller.ask(content, on: NSScreen.main)
        let (panel, _) = await readyCard("卡片")
        await body(panel)
        return await result
    }

    /// 等到条件成立，最多 `timeout`。返回条件最后是否成立。
    @discardableResult
    private static func waitUntil(
        timeout: Duration = .seconds(3), _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// 否定的检查（某个操作不应带来变化）没有可以等待的信号，只能观察一段时间。
    private static func observe() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// 等卡片就绪：卡片是可见的 key window，正文的文本框是第一响应者（`FocusingTextView` 异步获得焦点）。
    /// 就绪之前发出的按键会送到别处，这里不按固定时间等待。
    private static func readyCard(_ label: String) async -> (panel: FloatingPanel, editor: NSTextView) {
        var ready: (FloatingPanel, NSTextView)?
        let start = ContinuousClock.now
        let isReady = await waitUntil(timeout: .seconds(10)) {
            guard
                let panel = NSApp.windows.compactMap({ $0 as? FloatingPanel }).first(where: {
                    $0.isKeyWindow && $0.isVisible
                }),
                let editor = panel.firstResponder as? NSTextView, !editor.isFieldEditor
            else { return false }
            ready = (panel, editor)
            return true
        }
        let elapsed = ContinuousClock.now - start
        if elapsed > .seconds(1) {
            // 正常不到 0.1 秒。慢的时候记下来，区分启动慢和拿不到焦点
            print("SLOW: \(label)用了 \(elapsed.formatted(.units(allowed: [.milliseconds])))才就绪")
        }
        guard isReady, let ready else {
            let key = NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil"
            let responder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            fail("\(label)没有就绪：key window=\(key)，第一响应者=\(responder)")
        }
        return ready
    }

    /// 卡片里正文的文本框，等它成为第一响应者。
    private static func textView(in panel: NSPanel) async -> NSTextView {
        let (ready, editor) = await readyCard("文本框")
        expect(ready === panel, "文本框应该在当前卡片里")
        return editor
    }

    /// 向卡片发送一次真实的按键，由 AppKit 走完本地监听和响应链。
    /// 等到松开事件开始分发：按下已经处理完（本地监听和文本框都是同步处理的）。
    private static func press(
        _ keyCode: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = [], in panel: NSPanel
    ) async {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let delivered = Flag()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            // 监听在发出按键之前才装上，这个键的松开就是这一次的
            if event.keyCode == keyCode { delivered.value = true }
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers, timestamp: timestamp,
                    windowNumber: panel.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
            else { fail("无法创建按键") }
            NSApp.postEvent(event, atStart: false)
        }
        guard await waitUntil({ delivered.value }) else { fail("按键 \(keyCode) 在 3 秒内没有分发") }
    }

    private final class Flag {
        var value = false
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) rethrows {
        checks += 1
        if try !condition() { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}
