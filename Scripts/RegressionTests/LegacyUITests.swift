import AppKit
import SwiftUI

/// D-107：macOS 14、15 的替代界面。在 macOS 14、15 上直接检查替代实现；在 macOS 26 及以上用 `-debug.forcesLegacyUI YES`
/// 启动时检查替代实现，不带参数时检查 macOS 26 起的路径。
///
/// 卡片放在和正式版一样的非激活无边框面板里，用 AppKit 的命中测试和合成的鼠标按下检查拖动范围：
/// 圆角外不拖动窗口，卡片内的空白处第一次按下就拖动，按钮和输入框不被拖动区域截获。
@main
struct LegacyUITests {
    nonisolated(unsafe) static var checks = 0

    /// 这次运行走的是不是替代实现：macOS 26 之前总是，macOS 26 起看调试开关。
    static let usesLegacy: Bool = {
        if #available(macOS 26, *) { return LegacyUI.isForced }
        return true
    }()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            let version = ProcessInfo.processInfo.operatingSystemVersionString
            print("mode: \(usesLegacy ? "legacy" : "current") on macOS \(version)")
            await verifyConfirmationCard()
            await verifyNameInputCard()
            await verifyTextEntryCard()
            print("PASS: \(checks) legacy UI checks")
            app.terminate(nil)
        }
        app.run()
    }

    // MARK: - 卡片

    private static func verifyConfirmationCard() async {
        let card = ConfirmationView(
            content: .init(
                systemImage: "lock.fill", title: "Paste into a password field?",
                message: "This field uses secure input, so wdrop doesn't paste automatically.",
                confirmTitle: "Paste"),
            onCancel: {}, onConfirm: {})
        await verify("确认卡片", card, cardWidth: 400)
    }

    private static func verifyNameInputCard() async {
        let card = NameInputView(
            content: .init(
                title: "New Collection", initialName: "Untitled Collection", placeholder: "Collection Name",
                confirmTitle: "Create"),
            field: .init(text: "Untitled Collection"), onCancel: {}, onConfirm: {})
        await verify("命名卡片", card, cardWidth: 340)
    }

    private static func verifyTextEntryCard() async {
        let content = TextEntryController.Content(title: "New Text", confirmTitle: "Add")
        let card = TextEntryView(content: content, field: .init(content), onCancel: {}, onConfirm: {})
        await verify("文本卡片", card, cardWidth: 480)
    }

    // MARK: - 检查

    private static func verify(_ name: String, _ card: some View, cardWidth: CGFloat) async {
        let panel = RecordingPanel()
        let host = NSHostingView(rootView: card)
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        panel.center()
        panel.orderFrontRegardless()
        await settle(until: { host.frame.width > 0 })
        await settle(until: { !usesLegacy || dragViews(in: host).first?.outline != nil })

        let margin = FloatingCard.shadowMargin
        let size = host.bounds.size
        expect(
            abs(size.width - cardWidth - margin * 2) < 1, "\(name)：卡片宽度应为 \(cardWidth)，实际 \(size.width - margin * 2)")
        let card = CGRect(x: margin, y: margin, width: size.width - margin * 2, height: size.height - margin * 2)
        let drags = dragViews(in: host)

        guard usesLegacy else {
            // macOS 26 起由 WindowDragGesture 处理，不放旧的拖动视图
            expect(drags.isEmpty, "\(name)：当前系统路径不应有旧系统的拖动视图")
            panel.orderOut(nil)
            return
        }

        expect(drags.count == 1, "\(name)：旧系统路径应有一个拖动视图，实际 \(drags.count)")
        expect(drags.first?.acceptsFirstMouse(for: nil) == true, "\(name)：拖动视图要接受第一次按下")

        // 四个角向内 2 pt、5 pt 都在 24 pt 圆角之外：不命中拖动视图，按下不拖动窗口
        for inset in [CGFloat(2), 5] {
            for (dx, dy) in [
                (inset, inset), (card.width - inset, inset), (inset, card.height - inset),
                (card.width - inset, card.height - inset),
            ] {
                let point = NSPoint(x: card.minX + dx, y: card.minY + dy)
                expect(!(hit(panel, point) is WindowDragView), "\(name)：圆角外 \(point) 不应命中拖动视图")
                expect(!press(panel, at: point), "\(name)：圆角外 \(point) 按下不应拖动窗口")
            }
        }

        // 左下角向内 30 pt 是按钮行左侧的空白：命中拖动视图，第一次按下就拖动窗口
        let blank = NSPoint(x: card.minX + 30, y: card.minY + 30)
        expect(hit(panel, blank) is WindowDragView, "\(name)：空白处 \(blank) 应命中拖动视图，实际 \(describe(hit(panel, blank)))")
        expect(press(panel, at: blank), "\(name)：空白处按下应拖动窗口")

        // 确认按钮在右下角：按钮自己接收按下，不被拖动区域截获（只做命中测试，按钮的跟踪循环要等松开）
        let button = NSPoint(x: card.maxX - 20 - 18, y: card.minY + 20 + 12)
        expect(!(hit(panel, button) is WindowDragView), "\(name)：按钮 \(button) 不应命中拖动视图")

        // 输入框：在 AppKit 的视图树里找到文本框，在中心做命中测试
        for field in textInputs(in: host) {
            let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
            let target = hit(panel, center)
            expect(!(target is WindowDragView), "\(name)：输入框 \(type(of: field)) 不应被拖动区域截获")
        }
        panel.orderOut(nil)
    }

    /// 窗口坐标系中的点（左下角为原点）。
    private static func hit(_ panel: NSPanel, _ point: NSPoint) -> NSView? {
        guard let frame = panel.contentView?.superview else { return nil }
        return frame.hitTest(point)
    }

    /// 发送一次按下和松开，返回窗口是否收到了拖动请求。
    private static func press(_ panel: RecordingPanel, at point: NSPoint) -> Bool {
        panel.drags = 0
        guard
            let down = NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
            let up = NSEvent.mouseEvent(
                with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        else { fail("无法创建鼠标事件") }
        // 先排好松开，控件进入跟踪循环时也能结束
        NSApp.postEvent(up, atStart: false)
        panel.sendEvent(down)
        return panel.drags > 0
    }

    private static func dragViews(in view: NSView) -> [WindowDragView] {
        (view as? WindowDragView).map { [$0] } ?? view.subviews.flatMap(dragViews(in:))
    }

    private static func textInputs(in view: NSView) -> [NSView] {
        let own: [NSView] = view is NSTextField || view is NSTextView ? [view] : []
        return own + view.subviews.flatMap(textInputs(in:))
    }

    private static func describe(_ view: NSView?) -> String {
        view.map { String(describing: type(of: $0)) } ?? "nil"
    }

    /// 等布局和 NSViewRepresentable 就绪，最多 2 秒。
    private static func settle(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try? await Task.sleep(for: .milliseconds(20))
        } while !condition() && ContinuousClock.now < deadline
    }

    private static func expect(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}

/// 和 FloatingPanel 相同的非激活无边框面板，只记录拖动请求，不真的移动窗口。
private final class RecordingPanel: NSPanel {
    var drags = 0

    init() {
        super.init(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isMovable = true
    }

    override var canBecomeKey: Bool { true }

    override func performDrag(with event: NSEvent) {
        drags += 1
    }
}
