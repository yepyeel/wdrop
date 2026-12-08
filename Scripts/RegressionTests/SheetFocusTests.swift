import AppKit

/// PRD-01 §6.1 / SH-06：焦点恢复期间的输入必须完整、有序，关闭后不能带入下一次打开。
/// 同时检查区域标签的切换（PRD-01 §3、§6.1）和弹出时的重置（SH-01、D-24）。
@main
enum SheetFocusTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let window = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 300, height: 50),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 280, height: 30))
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        defer { window.orderOut(nil) }

        let model = SheetModel()
        let first = key("w", code: 13, window: window)
        let second = key("a", code: 0, window: window)

        model.requestSearchFocus(replaying: first)
        model.requestSearchFocus(replaying: second)
        model.searchDidFocus()
        expect(field.currentEditor()?.string == "wa", "连续输入 wa 必须完整重放")

        model.searchDidFocus()
        expect(field.currentEditor()?.string == "wa", "重复焦点通知不能重复输入")

        model.requestSearchFocus(replaying: first)
        model.requestSearchFocus()
        model.searchDidFocus()
        expect(field.currentEditor()?.string == "waw", "额外的聚焦请求不能丢掉等待中的字符")

        model.requestSearchFocus(replaying: second)
        model.cancelPendingSearchInput()
        model.searchDidFocus()
        expect(field.currentEditor()?.string == "waw", "收起后不能再重放上次的字符")

        model.cycleTab(by: 1)
        expect(model.tab == .shelf, "⇥ 从剪贴板切到暂存")
        model.cycleTab(by: 1)
        model.cycleTab(by: 1)
        expect(model.tab == .clipboard, "⇥ 到最后一个标签后回到剪贴板")
        model.cycleTab(by: -1)
        expect(model.tab == .library, "⇧⇥ 从剪贴板切到库")

        model.showLibrary(.recentlyDeleted)
        model.select(.library)
        expect(model.libraryView == .recentlyDeleted, "点击已选中的库标签时保留当前视图")
        model.select(.shelf)
        model.select(.library)
        expect(model.libraryView == .all, "离开库标签后回到「全部」")

        model.showLibrary(.recentlyDeleted)
        model.query = "invoice"
        let blurRequest = model.searchBlurRequest
        model.requestSearchFocus(replaying: first)
        model.resetForPresentation()
        model.searchDidFocus()
        expect(
            model.tab == .clipboard && model.libraryView == .all && model.query.isEmpty
                && model.searchBlurRequest == blurRequest + 1,
            "弹出时回到剪贴板标签，清空并收起搜索框")
        expect(field.currentEditor()?.string == "waw", "弹出时不能重放上次等待中的字符")
        print("PASS: 11 Sheet model regressions")
    }

    private static func key(_ text: String, code: UInt16, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL: \(message)")
            exit(1)
        }
    }
}
