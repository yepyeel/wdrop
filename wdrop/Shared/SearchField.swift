import AppKit
import SwiftUI

/// 搜索输入框：放大镜图标 + 输入区 + 清除按钮。
///
/// 没有焦点且没有内容时收缩成 ghost 按钮（只有放大镜，没有背景，悬停时显示浅灰圆形背景），
/// 获得焦点或有内容时展开成输入框。
/// 焦点由调用方管理（传入 `FocusState` 绑定），方便调用方在弹出时自动聚焦。
struct SearchField: View {
    @Binding var text: String
    var prompt: LocalizedStringKey
    var isFocused: FocusState<Bool>.Binding
    /// 展开后的宽度。
    var expandedWidth: CGFloat = 280

    private static let height: CGFloat = 30
    private static let iconWidth: CGFloat = 18
    private static let animation = Animation.spring(duration: 0.3, bounce: 0.15)
    /// 浅色模式为白色；深色模式为浅灰（半透明白色叠在深色背景上）。
    private static let fill = Color(light: .white, dark: NSColor(white: 1, alpha: 0.16))

    private let shape = Capsule()

    @State private var isHovering = false

    private var isExpanded: Bool { isFocused.wrappedValue || !text.isEmpty }

    var body: some View {
        HStack(spacing: isExpanded ? 6 : 0) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(isExpanded ? .secondary : .primary)
                .frame(width: Self.iconWidth)
            // 收缩时仍保留输入区（宽度为 0），才能随时通过焦点展开
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused(isFocused)
                .frame(maxWidth: isExpanded ? .infinity : 0)
                .opacity(isExpanded ? 1 : 0)
            if !text.isEmpty {
                clearButton
            }
        }
        .padding(.horizontal, isExpanded ? 10 : (Self.height - Self.iconWidth) / 2)
        .frame(width: isExpanded ? expandedWidth : Self.height, height: Self.height)
        .background {
            shape
                .fill(backgroundFill)
                .shadow(color: .black.opacity(isExpanded ? 0.06 : 0), radius: 2, y: 1)
        }
        .overlay {
            shape
                .strokeBorder(
                    isFocused.wrappedValue ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(.separator),
                    lineWidth: 1
                )
                .opacity(isExpanded ? 1 : 0)
        }
        // 点击图标和留白处也能聚焦输入区，和系统输入框一致
        .contentShape(shape)
        .onTapGesture {
            isFocused.wrappedValue = true
        }
        .onHover { isHovering = $0 }
        .animation(Self.animation, value: isExpanded)
        .animation(.easeOut(duration: 0.15), value: isHovering)
    }

    private var backgroundFill: Color {
        if isExpanded { return Self.fill }
        return isHovering ? .controlHover : .clear
    }

    private var clearButton: some View {
        Button {
            text = ""
            isFocused.wrappedValue = true
        } label: {
            Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .accessibilityLabel(Text("Clear"))
    }
}

#Preview {
    @Previewable @State var text = ""
    @Previewable @FocusState var isFocused: Bool
    HStack {
        SearchField(text: $text, prompt: "Search", isFocused: $isFocused)
        Spacer()
        Button("Unfocus") { isFocused = false }
    }
    .frame(width: 400)
    .padding()
}
