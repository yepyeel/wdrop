import AppKit

/// 非激活浮动面板，用于底部 Sheet 和屏幕底部的提示（SH-07、SH-08）。
///
/// 能成为 key window 接收键盘输入，但不会激活 wdrop，前台 App 保持不变。
/// `.nonactivatingPanel` 必须在初始化时传入，之后再改不会完全生效。
final class FloatingPanel: NSPanel {
    private let allowsKey: Bool

    /// - Parameter canBecomeKey: 为 false 时永远不成为 key window，键盘输入留在原来的窗口（如快速查看留给 Sheet）。
    init(canBecomeKey: Bool = true) {
        allowsKey = canBecomeKey
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        // 高于 Dock（D-22：盖在 Dock 上面），在全屏 App 上也能显示
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        // 内容在窗口内滑动时，窗口阴影不会跟着更新，会留下残影
        hasShadow = false
    }

    // 无边框窗口默认不能成为 key window，Sheet 需要接收键盘输入
    override var canBecomeKey: Bool { allowsKey }

    override var canBecomeMain: Bool { false }
}
