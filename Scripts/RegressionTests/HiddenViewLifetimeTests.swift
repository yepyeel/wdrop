import AppKit
import SwiftUI

/// ST-26、SH-45：关闭卡片后释放编辑器和提示动作；仅使用临时内容，不读写剪贴板或用户数据。
@main
enum HiddenViewLifetimeTests {
    private static var checks = 0

    private final class Payload {
        let data = Data(repeating: 0x41, count: 1_048_576)
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            let timeout = Task {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                fail("生命周期验证超时")
            }
            await verifyEditorReleasedAfterClosing(saves: false)
            await verifyEditorReleasedAfterClosing(saves: true)
            await verifyDismissReleasesAction()
            await verifyOldDismissKeepsNewToast()
            timeout.cancel()
            print("PASS: \(checks) hidden view lifetime regressions")
            app.terminate(nil)
        }
        app.run()
    }

    /// 不访问控制器的私有状态：用真正的编辑器和按键检查，常驻控制器保持存活。
    private static func verifyEditorReleasedAfterClosing(saves: Bool) async {
        let controller = TextEntryController()
        let answer = Task {
            await controller.ask(
                .init(title: "Edit", confirmTitle: "Save", text: "Lifetime test content"), on: NSScreen.main)
        }
        await eventually("编辑卡片应显示文本框") { editingPanel().flatMap { textView(in: $0.contentView) } != nil }
        guard let panel = editingPanel() else { fail("编辑卡片没有成为 key window") }
        weak let editor = textView(in: panel.contentView)
        expect(editor != nil, "应取得真实文本编辑器")
        press(saves ? 36 : 53, saves ? "\r" : "\u{1B}", modifiers: saves ? .command : [], in: panel)
        let result = await answer.value
        expect(!panel.isVisible, "关闭后编辑卡片应隐藏")
        expect(saves ? result?.text == "Lifetime test content" : result == nil, "保存或取消的结果应保持正确")
        await eventually("关闭后应释放上一次文本编辑器") { editor == nil }
        expect(!controller.focusIfPresented(), "控制器仍存活，但上一编辑会话已经结束")
        withExtendedLifetime(controller) {}
    }

    private static func verifyDismissReleasesAction() async {
        let toast = ToastController()
        weak let payload = show(toast)
        expect(payload != nil, "显示期间应保留提示动作的数据")
        toast.dismiss()
        await eventually("提示消失后应释放动作数据") { payload == nil }
        withExtendedLifetime(toast) {}
    }

    /// 淡出完成回调可能晚于下一条提示，不能清空新的内容。
    private static func verifyOldDismissKeepsNewToast() async {
        let toast = ToastController()
        weak let previous = show(toast)
        toast.dismiss()
        weak let current = show(toast)
        await eventually("新提示替换后应释放旧动作数据") { previous == nil }
        try? await Task.sleep(for: .milliseconds(400))
        expect(current != nil, "旧提示的淡出回调不能释放新提示的数据")
        expect(NSApp.windows.contains { $0 is FloatingPanel && $0.isVisible }, "新提示应保持可见")
        toast.dismiss()
        await eventually("关闭新提示后应释放它的动作数据") { current == nil }
        withExtendedLifetime(toast) {}
    }

    private static func show(_ toast: ToastController) -> Payload {
        let payload = Payload()
        toast.show(
            "Lifetime test", systemImage: "info.circle", on: NSScreen.main,
            action: .init(title: "Undo") { _ = payload.data.count })
        return payload
    }

    private static func editingPanel() -> FloatingPanel? {
        NSApp.windows.compactMap { $0 as? FloatingPanel }.first(where: \.isKeyWindow)
    }

    /// 正文的文本框。跳过窗口共用的字段编辑器：名称输入框获得焦点时它也在视图树里，归窗口所有，不会释放。
    private static func textView(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let editor = view as? NSTextView, !editor.isFieldEditor { return editor }
        return view.subviews.lazy.compactMap { textView(in: $0) }.first
    }

    private static func press(
        _ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags, in panel: NSPanel
    ) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
            else { fail("无法创建测试按键") }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func eventually(_ message: String, _ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() {
                checks += 1
                return
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        fail(message)
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}
