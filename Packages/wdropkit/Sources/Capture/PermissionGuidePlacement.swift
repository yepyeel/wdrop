import CoreGraphics

/// 拖拽授权卡片的位置（OB-02、D-71）：贴在系统设置窗口的下方，用户把图标往上拖进列表。
public enum PermissionGuidePlacement {
    /// 窗口服务器的坐标（原点在主屏幕左上角）换成 AppKit 的屏幕坐标（原点在主屏幕左下角）。
    public static func appKitFrame(fromWindowServer frame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryScreenHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    /// 卡片和窗口水平居中对齐。窗口下方放不下时（窗口贴近屏幕底部或全屏）压在窗口底部，卡片不超出 `visibleFrame`。
    public static func cardFrame(
        size: CGSize, below window: CGRect, in visibleFrame: CGRect, gap: CGFloat = 8
    ) -> CGRect {
        let centeredX = window.midX - size.width / 2
        let x = max(visibleFrame.minX + gap, min(centeredX, visibleFrame.maxX - size.width - gap))
        let y = max(visibleFrame.minY + gap, window.minY - gap - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}
