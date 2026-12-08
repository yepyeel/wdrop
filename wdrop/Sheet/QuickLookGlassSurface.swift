import SwiftUI

/// SH-12：顶部标题与底部缩放栏共用原生 Liquid Glass，统一浅深色、折射和边缘高光。
/// macOS 14、15 上是混合窗口内容的系统模糊材质（D-107）。
struct QuickLookGlassSurface: View {
    var body: some View {
        Color.clear
            .glassSurface(in: Capsule(), blending: .withinWindow)
    }
}
