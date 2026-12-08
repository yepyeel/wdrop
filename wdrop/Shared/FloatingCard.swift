import AppKit
import SwiftUI

/// 浮动卡片（确认卡片、屏幕底部的提示）的外观。
enum FloatingCard {
    /// 卡片四周的透明边距。阴影的模糊会延伸到约两倍半径再加上偏移（12 × 2 + 4），
    /// 窗口要比卡片大出更多，阴影才能自然地淡出，不会在窗口边缘被裁出直边。
    static let shadowMargin: CGFloat = 40

    /// 叠在玻璃（macOS 14、15 上是系统模糊材质）上的底色：浅色模式为带一点点灰的白；深色模式为深灰。
    static let fill = Color(light: NSColor(white: 0.98, alpha: 0.8), dark: NSColor(white: 0.16, alpha: 0.8))
}

extension View {
    /// 玻璃材质上叠一层半透明的底色（`FloatingCard.fill`），再加细边框和柔和的阴影：
    /// 前面是浅色的 App 时也能清楚地区分出来。
    ///
    /// 调用方要在外面留出 `FloatingCard.shadowMargin` 的透明边距。
    func floatingCard<S: InsettableShape>(in shape: S) -> some View {
        self
            .background {
                shape
                    .fill(FloatingCard.fill)
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
            }
            .overlay {
                shape.strokeBorder(.separator, lineWidth: 1)
            }
            .glassSurface(in: shape)
    }
}
