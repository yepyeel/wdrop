import SwiftUI

/// 提示的内容：图标、文字，以及可选的操作按钮。
struct ToastView: View {
    let message: LocalizedStringKey
    let systemImage: String
    let actionTitle: LocalizedStringKey?
    let onAction: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
            Text(message)
            if let actionTitle {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .floatingCard(in: Capsule())
        .padding(FloatingCard.shadowMargin)
        .fixedSize()
    }
}

#Preview {
    VStack(spacing: 12) {
        ToastView(
            message: "Copied. Press ⌘V to paste.", systemImage: "doc.on.clipboard", actionTitle: "Turn On",
            onAction: {})
        ToastView(
            message: "This field doesn't allow pasting. Copied instead.", systemImage: "lock", actionTitle: nil,
            onAction: {})
    }
    .padding()
}
