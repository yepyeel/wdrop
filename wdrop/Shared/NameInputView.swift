import Core
import Observation
import SwiftUI

/// 输入名称的卡片（D-58）：标题、输入框、「取消」和确认按钮；集合还可以选颜色（D-87）。
/// 外观和确认卡片一致，不放图标。↩、Esc 由 `ConfirmationController` 处理。
struct NameInputView: View {
    /// 输入的名称。卡片关闭后由 `ConfirmationController` 读取。
    @Observable
    final class Field {
        var text: String
        /// D-87：集合的颜色，其他名称没有。
        var color: CollectionColor?

        init(text: String, color: CollectionColor? = nil) {
            self.text = text
            self.color = color
        }

        /// 去掉首尾空白后的名称。
        var name: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    let content: ConfirmationController.NameContent
    @Bindable var field: Field
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(content.title)
                .font(.headline)
            TextField(content.placeholder, text: $field.text)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($isFocused)
            if let color = field.color {
                CollectionColorPicker(
                    selection: Binding {
                        color
                    } set: {
                        field.color = $0
                    })
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(content.confirmTitle, action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(field.name.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 340)
        // 按住卡片的空白处拖动窗口；按钮和输入框仍然响应点击
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
        .floatingCard(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(FloatingCard.shadowMargin)
        // 文本框获得焦点时会全选已有的名称，直接打字就能替换
        .onAppear { isFocused = true }
    }
}

#Preview {
    NameInputView(
        content: .init(
            title: "New Collection", initialName: "Untitled Collection", placeholder: "Collection Name",
            confirmTitle: "Create"),
        field: .init(text: "Untitled Collection"),
        onCancel: {},
        onConfirm: {}
    )
    .padding()
}
