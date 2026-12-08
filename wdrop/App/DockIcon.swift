import AppKit

/// PRD-00 §11：打开管理窗口（设置也在其中，D-61）时临时显示 Dock 图标，关闭后再隐藏。
enum DockIcon {
    private static var windows: Set<ObjectIdentifier> = []

    /// 打开管理窗口（PRD-01 §9）：显示 Dock 图标，激活 wdrop，窗口到最前面并成为 key window。
    ///
    /// 不用 `NSApp.activate()`：它只是请求激活，前台是其他 App 时系统可以拒绝。例如 Sheet（非激活面板）是 key window 时，
    /// 从它的更多菜单或菜单栏菜单打开窗口，请求每次都被拒绝，窗口留在原来的前台 App 后面，也不是 key window。
    /// 打开窗口是用户明确的操作，所以不等其他 App 让出前台。
    static func present(_ controller: NSWindowController) {
        show(for: controller.window)
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    private static func show(for window: NSWindow?) {
        guard let window else { return }
        windows.insert(ObjectIdentifier(window))
        NSApp.setActivationPolicy(.regular)
    }

    static func windowWillClose(_ window: NSWindow?) {
        guard let window else { return }
        windows.remove(ObjectIdentifier(window))
        if windows.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
