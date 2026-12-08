import SwiftUI

/// SH-12：顶部标题与底部缩放栏共用原生 Liquid Glass，统一浅深色、折射和边缘高光。
struct QuickLookGlassSurface: View {
    var body: some View {
        Color.clear
            .glassEffect(.regular, in: .capsule)
    }
}
