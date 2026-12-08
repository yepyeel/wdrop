import AppKit
import SwiftUI

/// 屏幕底部的简短提示，几秒后自动消失（如粘贴失败的原因、SH-45 的投放结果）。
///
/// 显示时不成为 key window，前台 App 继续接收键盘输入，用户可以直接按 ⌘V。
final class ToastController {
    struct Action {
        let title: LocalizedStringKey
        let perform: () -> Void
    }

    private static let minimumBottomInset: CGFloat = 32
    private static let fadeDuration: TimeInterval = 0.2

    private let panel = FloatingPanel()
    private let hostingController = NSHostingController(rootView: AnyView(EmptyView()))
    /// 正在显示的提示所在的屏幕。
    private var screen: NSScreen?
    private var dismissTask: Task<Void, Never>?
    /// 每显示一次加 1。淡出动画结束时据此判断期间有没有显示新的提示，避免把新提示也移除。
    private var generation = 0

    init() {
        // 窗口尺寸由这里按内容计算后设置，不让 SwiftUI 自动调整
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        // 点击「撤销」等按钮时不成为 key window：Sheet 打开时，否则 Sheet 会失去 key 状态而收起
        panel.becomesKeyOnlyIfNeeded = true
    }

    /// 没有 Sheet 时提示卡片的底边到屏幕底边的距离：在 Dock 上方留一点空隙（D-57）。
    /// `visibleFrame` 扣掉了屏幕底部的 Dock；Dock 在两侧或自动隐藏时，离屏幕底边 32 pt。
    static func restingBottomInset(on screen: NSScreen?) -> CGFloat {
        guard let screen else { return minimumBottomInset }
        return max(minimumBottomInset, screen.visibleFrame.minY - screen.frame.minY + 12)
    }

    /// 在指定屏幕的底部居中显示提示；有操作按钮时多停留一会儿，方便点击。
    /// `bottomInset` 是卡片底边到屏幕底边的距离：Sheet 打开时，提示浮在 Sheet 上方；nil 时在 Dock 上方。
    /// `centerX` 是卡片中线的横坐标（屏幕坐标），nil 时在屏幕正中：管理窗口中的提示显示在窗口底部。
    func show(
        _ message: LocalizedStringKey, systemImage: String, on screen: NSScreen?,
        bottomInset: CGFloat? = nil, centerX: CGFloat? = nil, action: Action? = nil
    ) {
        guard let screen = screen ?? NSScreen.withMouse else { return }
        self.screen = screen
        let bottomInset = bottomInset ?? Self.restingBottomInset(on: screen)
        generation += 1
        hostingController.rootView = AnyView(
            ToastView(message: message, systemImage: systemImage, actionTitle: action?.title) { [weak self] in
                action?.perform()
                self?.dismiss()
            })

        // 不能用 NSHostingView.fittingSize：sizingOptions 为空时它不计算 SwiftUI 内容，会得到 0
        let size = hostingController.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        panel.setFrame(
            NSRect(
                x: (centerX ?? screen.frame.midX) - size.width / 2,
                // 窗口比卡片四周各大出一圈透明边距
                y: screen.frame.minY + bottomInset - FloatingCard.shadowMargin,
                width: size.width,
                height: size.height
            ),
            display: true
        )
        panel.alphaValue = 0
        // 只显示，不成为 key window
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            panel.animator().alphaValue = 1
        }

        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(action == nil ? 3 : 5))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    /// 把显示中的提示移到新的高度并放到最前面：Sheet 弹出或收起时跟着移动（D-57）。
    /// `animated` 为 true 时按当前 `NSAnimationContext` 的动画移过去。提示在其他屏幕上时不动。
    func move(on screen: NSScreen?, bottomInset: CGFloat, animated: Bool) {
        guard panel.isVisible, let screen, screen == self.screen else { return }
        var frame = panel.frame
        // 窗口比卡片四周各大出一圈透明边距
        frame.origin.y = screen.frame.minY + bottomInset - FloatingCard.shadowMargin
        (animated ? panel.animator() : panel).setFrame(frame, display: true)
        // Sheet 弹出时排到了提示前面
        panel.orderFrontRegardless()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        let dismissedGeneration = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == dismissedGeneration else { return }
                self.panel.orderOut(nil)
                // SH-45：淡出后释放动作闭包及其撤销数据；期间的新提示不能被旧回调清空。
                self.hostingController.rootView = AnyView(EmptyView())
                self.screen = nil
            }
        }
    }
}
