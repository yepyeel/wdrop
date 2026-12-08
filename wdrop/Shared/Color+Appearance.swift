import AppKit
import SwiftUI

extension Color {
    /// 没有背景的按钮（搜索框收起时的放大镜、区域标签等）悬停时的底色。
    static let controlHover = Color(light: NSColor(white: 0, alpha: 0.06), dark: NSColor(white: 1, alpha: 0.1))

    /// 顶部栏中间的分段轨道（区域标签、多选条）的底色：系统灰，不描边。
    static let segmentTrack = Color(
        light: NSColor(srgbRed: 118 / 255, green: 118 / 255, blue: 128 / 255, alpha: 0.14),
        dark: NSColor(srgbRed: 118 / 255, green: 118 / 255, blue: 128 / 255, alpha: 0.3))

    /// 分段轨道中当前那一段的胶囊：浅色为白色，深色为半透明白。
    static let segmentSelected = Color(light: .white, dark: NSColor(white: 1, alpha: 0.22))

    /// 随浅色 / 深色模式变化的颜色。后台生成的内容（如代码着色）也会用到。
    nonisolated init(light: NSColor, dark: NSColor) {
        self.init(
            nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            })
    }
}
