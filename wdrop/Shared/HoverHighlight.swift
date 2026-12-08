import SwiftUI

/// 没有背景的按钮：悬停时显示浅灰底色。
private struct HoverHighlight<S: Shape>: ViewModifier {
    let shape: S
    let isEnabled: Bool
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background {
                shape.fill(isHovering && isEnabled ? Color.controlHover : .clear)
            }
            .contentShape(shape)
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.15), value: isHovering)
    }
}

extension View {
    /// 悬停时在 `shape` 中显示浅灰底色（`Color.controlHover`）；`isEnabled` 为 false 时不显示。
    func hoverHighlight(in shape: some Shape, isEnabled: Bool = true) -> some View {
        modifier(HoverHighlight(shape: shape, isEnabled: isEnabled))
    }
}
