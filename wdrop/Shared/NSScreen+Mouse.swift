import AppKit

extension NSScreen {
    /// 鼠标所在的屏幕（SH-07）。wdrop 的窗口和提示都显示在这块屏幕上；找不到时用主屏幕。
    ///
    /// 不直接用 `NSScreen.main`：多显示器时，它是有键盘焦点的窗口所在的屏幕，不一定是用户正在看的那块。
    static var withMouse: NSScreen? {
        #if DEBUG
            // 截落地页用的图时（Scripts/land-page-shots.sh）固定用最清晰的屏幕，不跟着鼠标走：
            // 鼠标在 1x 的外接显示器上时，截出来的图不够清晰
            if UserDefaults.standard.bool(forKey: "debug.usesSharpestScreen") {
                return screens.max { $0.backingScaleFactor < $1.backingScaleFactor }
            }
        #endif
        let location = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(location, $0.frame, false) } ?? main
    }
}
