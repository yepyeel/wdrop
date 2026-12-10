import AppKit
import Core
import OSLog
import SwiftUI

/// 需要用户确认的提示卡片，显示在屏幕正中间（如 D-23 的安全输入确认），和系统弹窗的位置一致。
/// 也用来输入名称（D-58）。
///
/// 卡片成为 key window 但不激活 wdrop：↩ 确认，Esc 取消；点击其他地方也算取消。
final class ConfirmationController: NSObject, NSWindowDelegate {
    struct Content {
        /// U-09：需要强调删除后果的确认按钮使用危险态。
        enum Style: Equatable {
            case standard, destructive
        }

        let systemImage: String
        let title: LocalizedStringKey
        let message: LocalizedStringKey
        let confirmTitle: LocalizedStringKey
        /// 第三个选项，如大文件询问中的「保持引用」（ST-21）。
        var alternateTitle: LocalizedStringKey?
        var style: Style = .standard
    }

    /// 输入名称的卡片（ST-24 集合名称、ST-25 重命名）。
    struct NameContent {
        let title: LocalizedStringKey
        let initialName: String
        let placeholder: LocalizedStringKey
        let confirmTitle: LocalizedStringKey
    }

    /// 用户的选择。
    enum Choice {
        case confirm, alternate, cancel
    }

    private let panel = FloatingPanel()
    private let hostingController = NSHostingController(rootView: AnyView(EmptyView()))
    private var keyMonitor: Any?
    private var continuation: CheckedContinuation<Choice, Never>?
    /// 按 ↩ 时能否确认：输入名称时名称不能为空。
    private var canConfirm: () -> Bool = { true }
    #if DEBUG
        private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Confirmation")
    #endif

    override init() {
        super.init()
        // 窗口尺寸由这里按内容计算后设置，不让 SwiftUI 自动调整
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        panel.delegate = self
        // 卡片可以拖动，避免挡住用户要看的内容。拖动由 ConfirmationView 中的 windowDraggable 处理；
        // 不用 isMovableByWindowBackground：SwiftUI 按钮没有自己的 AppKit 视图，点击按钮也会被当成拖动窗口
        panel.isMovable = true
    }

    /// 在指定屏幕的正中间显示，返回用户是否确认。
    func ask(_ content: Content, on screen: NSScreen?) async -> Bool {
        await choose(content, on: screen) == .confirm
    }

    /// 在指定屏幕的正中间显示，返回用户的选择。没有第三个选项时只会返回确认或取消。
    func choose(_ content: Content, on screen: NSScreen?) async -> Choice {
        await present(
            ConfirmationView(
                content: content,
                onCancel: { [weak self] in self?.finish(.cancel) },
                onAlternate: { [weak self] in self?.finish(.alternate) },
                onConfirm: { [weak self] in self?.finish(.confirm) }
            ),
            on: screen, canConfirm: { true })
    }

    /// D-58：在指定屏幕的正中间请用户输入名称，输入框获得焦点并全选。返回去掉首尾空白的名称；取消时返回 nil。
    func askName(_ content: NameContent, on screen: NSScreen?) async -> String? {
        await ask(content, field: .init(text: content.initialName), on: screen)
    }

    /// D-87：输入集合的名称，同时选颜色。取消时返回 nil。
    func askCollection(
        _ content: NameContent, color: CollectionColor, on screen: NSScreen?
    ) async -> (name: String, color: CollectionColor)? {
        let field = NameInputView.Field(text: content.initialName, color: color)
        return await ask(content, field: field, on: screen).map { ($0, field.color ?? color) }
    }

    private func ask(_ content: NameContent, field: NameInputView.Field, on screen: NSScreen?) async -> String? {
        let choice = await present(
            NameInputView(
                content: content, field: field,
                onCancel: { [weak self] in self?.finish(.cancel) },
                onConfirm: { [weak self] in self?.finish(.confirm) }
            )
            // 每次都是新的视图，重新获得焦点并全选，不沿用上次的输入状态
            .id(UUID()),
            on: screen, canConfirm: { !field.name.isEmpty })
        return choice == .confirm && !field.name.isEmpty ? field.name : nil
    }

    private func present(_ view: some View, on screen: NSScreen?, canConfirm: @escaping () -> Bool) async -> Choice {
        // 上一个确认还没有结束时，按取消处理
        finish(.cancel)
        guard let screen = screen ?? NSScreen.withMouse else { return .cancel }

        self.canConfirm = canConfirm
        hostingController.rootView = AnyView(view)
        // 不能用 NSHostingView.fittingSize：sizingOptions 为空时它不计算 SwiftUI 内容，会得到 0
        let size = hostingController.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        // 用可见区域的中心，不受菜单栏和 Dock 影响
        let visible = screen.visibleFrame
        panel.setFrame(
            NSRect(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2,
                width: size.width,
                height: size.height
            ),
            display: true
        )
        #if DEBUG
            logger.notice(
                """
                show: screen=\(screen.localizedName, privacy: .public) \
                visible=\(NSStringFromRect(visible), privacy: .public) \
                frame=\(NSStringFromRect(self.panel.frame), privacy: .public)
                """
            )
        #endif
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        // 显式传入 completionHandler，使用同步版本，不在这里等待动画结束
        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }, completionHandler: nil)
        installKeyMonitor()

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    /// D-23：所属操作失效时关闭卡片，让等待确认的任务按取消结束。
    func cancel() {
        finish(.cancel)
    }

    // 点击其他地方时卡片失去 key 状态，按取消处理
    func windowDidResignKey(_ notification: Notification) {
        #if DEBUG
            if continuation != nil {
                let event = NSApp.currentEvent.map { String(describing: $0.type) } ?? "-"
                let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
                logger.notice(
                    """
                    resignKey: currentEvent=\(event, privacy: .public) frontmost=\(frontmost, privacy: .public) \
                    newKeyWindow=\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "-", privacy: .public)
                    """
                )
            }
        #endif
        finish(.cancel)
    }

    private func finish(_ choice: Choice) {
        guard let continuation else { return }
        self.continuation = nil
        removeKeyMonitor()
        // 立即移除，让前台 App 的窗口尽快重新成为 key window
        panel.orderOut(nil)
        // 不留着旧内容：macOS 26 上，下一张输入名称的卡片直接替换旧卡片时，输入框得不到焦点（D-58）
        hostingController.rootView = AnyView(EmptyView())
        continuation.resume(returning: choice)
    }

    // ↩ 确认、Esc 取消。按钮上的 keyboardShortcut 只用来显示默认按钮的样式，按键在这里处理，
    // 不依赖非激活面板中的按键分发
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            // 输入名称时输入法正在组字（如拼音）：回车确认组字、Esc 取消组字，交给输入法
            if let editor = self.panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                return event
            }
            switch event.keyCode {
            case 36, 76:  // ↩ / 小键盘 Enter
                // D-23：长按触发粘贴的回车不能顺便确认。吞掉重复事件，避免默认按钮再处理它。
                guard !event.isARepeat, self.canConfirm() else { return nil }
                self.finish(.confirm)
                return nil
            case 53:  // Esc
                self.finish(.cancel)
                return nil
            default:
                return TextEditingKeys.perform(event, in: self.panel) ? nil : event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }
}
