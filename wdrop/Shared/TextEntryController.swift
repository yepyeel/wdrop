import AppKit
import Observation
import SwiftUI

/// 写或修改一段文字的卡片（ST-26、ST-27），显示在屏幕正中间。外观和确认卡片一致，不激活 wdrop（D-58）。
///
/// 不和 `ConfirmationController` 共用：那边的卡片点击其他地方、或开始一次粘贴时就取消，这里用户写的内容不能这样丢掉。
/// 所以点击其他地方时卡片留着（可以去别的窗口复制内容），有改动时 Esc 也不关闭，只有点「取消」才放弃。
final class TextEntryController: NSObject {
    /// D-89：Sheet 和管理窗口共用，整个 App 同时只保留一张编辑卡片。
    static let shared = TextEntryController()
    /// 正开着的卡片，没有时为 nil。SH-06、D-89：Sheet 据此判断焦点只是交给了卡片，还是离开了 Sheet 和卡片；
    /// 不用 `shared` 判断，避免没打开过卡片时创建它。
    private(set) static weak var presented: TextEntryController?

    struct Content {
        let title: LocalizedStringKey
        let confirmTitle: LocalizedStringKey
        /// 用户起的名称，没有时为空。
        var name = ""
        var text = ""
        /// 富文本只能按纯文字修改，内容改了之后提示格式会去掉。
        var losesFormatting = false
    }

    /// 用户写的内容。名称已去掉首尾空白，为空表示不起名称。
    struct Result {
        let name: String
        let text: String
    }

    private let panel = FloatingPanel()
    private let hostingController = NSHostingController(rootView: AnyView(EmptyView()))
    private var keyMonitor: Any?
    private var continuation: CheckedContinuation<Result?, Never>?
    private var field: TextEntryView.Field?
    private var save: ((Result) -> Bool)?

    override init() {
        super.init()
        // 窗口尺寸由这里按内容计算后设置，不让 SwiftUI 自动调整
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        // 卡片可以拖动，拖动由 TextEntryView 中的 WindowDragGesture 处理（原因见 ConfirmationController）
        panel.isMovable = true
    }

    /// 已有卡片时只把它拿到最前面。调用方先检查，避免第二次请求结束时把焦点抢回宿主窗口。
    @discardableResult
    func focusIfPresented() -> Bool {
        guard continuation != nil else { return false }
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    /// `window` 是不是这张卡片。
    func owns(_ window: NSWindow?) -> Bool {
        window === panel
    }

    /// 在指定屏幕的正中间显示，返回用户写的内容；放弃时返回 nil。
    /// 已经有一张卡片时不替换它（上面可能有没保存的内容），把它拿到最前面，这次返回 nil。
    /// ST-26：先保存再关闭；保存失败返回 false，卡片和输入状态都保留，可继续编辑、复制或重试。
    func ask(
        _ content: Content, on screen: NSScreen?, save: @escaping (Result) -> Bool = { _ in true }
    ) async -> Result? {
        guard !focusIfPresented() else { return nil }
        guard let screen = screen ?? NSScreen.withMouse else { return nil }
        self.save = save

        let field = TextEntryView.Field(content)
        self.field = field
        hostingController.rootView = AnyView(
            TextEntryView(
                content: content, field: field,
                onCancel: { [weak self] in self?.finish(nil) },
                onConfirm: { [weak self] in self?.confirm() }
            )
            // 每次都是新的视图，重新获得焦点，不沿用上次的输入状态
            .id(UUID()))
        // 不能用 NSHostingView.fittingSize：sizingOptions 为空时它不计算 SwiftUI 内容，会得到 0
        let size = hostingController.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        // 用可见区域的中心，不受菜单栏和 Dock 影响
        let visible = screen.visibleFrame
        panel.setFrame(
            NSRect(
                x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                width: size.width, height: size.height),
            display: true)
        panel.alphaValue = 0
        // 在成为 key window 之前登记：Sheet 这时失去 key 状态，要知道焦点是交给了卡片
        Self.presented = self
        panel.makeKeyAndOrderFront(nil)
        // 显式传入 completionHandler，使用同步版本，不在这里等待动画结束
        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }, completionHandler: nil)
        installKeyMonitor()

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    private func confirm() {
        guard let field, field.canConfirm else { return }
        let result = Result(name: field.trimmedName, text: field.text)
        guard save?(result) ?? true else { return }
        finish(result)
    }

    private func finish(_ result: Result?) {
        guard let continuation else { return }
        self.continuation = nil
        save = nil
        field = nil
        removeKeyMonitor()
        // 先注销再移除：关闭卡片时失去 key 状态不算点击了 Sheet 外面（SH-06）
        if Self.presented === self { Self.presented = nil }
        // 立即移除，让前台 App 的窗口尽快重新成为 key window
        panel.orderOut(nil)
        // ST-26、ST-27：会话结束后不让常驻卡片继续保留全文和文本编辑器。
        hostingController.rootView = AnyView(EmptyView())
        continuation.resume(returning: result)
    }

    /// ⌘↩ 保存，↩ 是换行；Esc 只在没有改动时关闭。
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            // 输入法正在组字（如拼音）：回车确认组字、Esc 取消组字，交给输入法
            if let editor = self.panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                return event
            }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch (event.keyCode, modifiers) {
            case (36, .command), (76, .command):  // ⌘↩ / ⌘ 小键盘 Enter
                self.confirm()
                return nil
            case (53, _):  // Esc
                if self.field?.hasChanges == true {
                    NSSound.beep()
                } else {
                    self.finish(nil)
                }
                return nil
            default:
                return TextEditingKeys.perform(event, in: self.panel) ? nil : event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }
}

/// D-89：卡片在 wdrop 处于后台时也能接收编辑快捷键，由卡片直接转发给文本框。
enum TextEditingKeys {
    /// 把编辑按键交给窗口当前的文本框。返回 true 表示已处理。
    static func perform(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let editor = window.firstResponder as? NSTextView else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("x", .command): editor.cut(nil)
        case ("c", .command): editor.copy(nil)
        case ("v", .command): editor.paste(nil)
        case ("a", .command): editor.selectAll(nil)
        case ("z", .command): editor.undoManager?.undo()
        case ("z", [.command, .shift]): editor.undoManager?.redo()
        default: return false
        }
        return true
    }
}

/// 卡片的内容：标题、名称（可以不填）、多行文字、「取消」和确认按钮。↩、Esc 由 `TextEntryController` 处理。
struct TextEntryView: View {
    @Observable
    final class Field {
        var name: String
        var text: String
        private let originalName: String
        private let originalText: String

        init(_ content: TextEntryController.Content) {
            name = content.name
            text = content.text
            originalName = content.name
            originalText = content.text
        }

        var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
        var isTextChanged: Bool { text != originalText }
        var hasChanges: Bool { isTextChanged || name != originalName }
        /// 文字不能为空。
        var canConfirm: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    let content: TextEntryController.Content
    @Bindable var field: Field
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(content.title)
                .font(.headline)
            TextField("Name (Optional)", text: $field.name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
            PlainTextEditor(text: $field.text)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                }
                .frame(height: 240)
                .accessibilityLabel(Text("Content"))
            HStack {
                if content.losesFormatting, field.isTextChanged {
                    Text("Saving removes the original formatting.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                Button(content.confirmTitle, action: onConfirm)
                    // ↩ 在文本框里是换行，确认用 ⌘↩
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!field.canConfirm)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 480)
        // 按住卡片的空白处拖动窗口；按钮和输入框仍然响应点击
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
        .floatingCard(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(FloatingCard.shadowMargin)
    }
}

/// 纯文本多行编辑器：直接用 AppKit 的 `NSScrollView` + `NSTextView`，滚动条样式和宽度完全跟随系统设置
/// （SwiftUI 的 `TextEditor` 内部会强制固定为传统粗滚动条）。
private struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = FocusingTextView()
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = context.coordinator
        textView.string = text

        let scrollView = OverlayScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
        }
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if !textView.hasMarkedText(), textView.string != text {
            textView.string = text
        }
    }

    /// 始终使用 macOS 系统原生浮层滚动条（与 `SettingsForm` 一致）：静止时自动隐藏、滚动时以细条浮现，
    /// 避免接外接鼠标时系统切换到粗灰常驻滚槽。
    final class OverlayScrollView: NSScrollView {
        override var scrollerStyle: NSScroller.Style {
            get { super.scrollerStyle }
            set { super.scrollerStyle = .overlay }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let value = textView.string
            if text.wrappedValue != value {
                text.wrappedValue = value
            }
        }
    }

    /// 首次进入窗口时自动获得焦点，让卡片弹出后可以直接打字。
    final class FocusingTextView: NSTextView {
        private var didFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !didFocus, let window else { return }
            didFocus = true
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}

#Preview {
    TextEntryView(
        content: .init(title: "New Text", confirmTitle: "Add"),
        field: .init(.init(title: "New Text", confirmTitle: "Add")),
        onCancel: {},
        onConfirm: {}
    )
    .padding()
}
