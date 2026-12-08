import SwiftUI

/// 确认卡片的内容：图标、标题、说明，以及「取消」、可选的第三个选项和确认按钮。
struct ConfirmationView: View {
    let content: ConfirmationController.Content
    let onCancel: () -> Void
    var onAlternate: () -> Void = {}
    let onConfirm: () -> Void

    private var isDestructive: Bool { content.style == .destructive }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: content.systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isDestructive ? .red : .orange)
                    .frame(width: 40, height: 40)
                    .background((isDestructive ? Color.red : Color.orange).opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(content.title)
                        .font(.headline)
                    Text(content.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                if let alternateTitle = content.alternateTitle {
                    Button(alternateTitle, action: onAlternate)
                }
                Button(content.confirmTitle, role: isDestructive ? .destructive : nil, action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(isDestructive ? .red : nil)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 400)
        // 按住卡片的空白处拖动窗口；按钮仍然响应点击
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
        .floatingCard(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(FloatingCard.shadowMargin)
    }
}

#Preview {
    ConfirmationView(
        content: .init(
            systemImage: "lock.fill",
            title: "Paste into a password field?",
            message:
                "This field uses secure input, so wdrop doesn't paste automatically. The content is already on the clipboard.",
            confirmTitle: "Paste"
        ),
        onCancel: {},
        onConfirm: {}
    )
    .padding()
}
