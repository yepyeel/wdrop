import AppKit

/// Sheet 窗口的内容视图：放着 SwiftUI 的界面，并接收拖入的内容（PRD-01 §7）。
///
/// 用 AppKit 接收拖拽，而不是 SwiftUI 的 `onDrop`：SwiftUI 的投放操作没有「制作替身」，
/// 不能显示引用的箭头角标（ST-04）；这里还能直接读取拖拽剪贴板和其他 App 承诺提供的文件。
final class SheetContainerView: NSView {
    /// 拖拽进入、移动（修饰键变化时也会定期调用）、离开和松手。位置是窗口坐标，左上角为原点。
    var onDragEntered: (NSDraggingInfo) -> Bool = { _ in false }
    var onDragUpdated: (NSDraggingInfo, CGPoint) -> NSDragOperation = { _, _ in [] }
    var onDragExited: () -> Void = {}
    var onPerformDrop: (NSDraggingInfo, CGPoint) -> Bool = { _, _ in false }

    override var isFlipped: Bool { true }

    // SH-01、D-24：弹出时由容器接收键盘输入，避免 AppKit 自动把焦点交给收起的搜索框。
    override var acceptsFirstResponder: Bool { true }

    init(content: NSView) {
        super.init(frame: .zero)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        registerForDraggedTypes(Self.draggedTypes)
    }

    /// 能接收的拖拽内容：文件、链接、文字、图片、颜色，以及其他 App 承诺提供的文件。菜单栏图标也接收这些（ST-07）。
    static let draggedTypes: [NSPasteboard.PasteboardType] =
        [.fileURL, .URL, .string, .rtf, .html, .png, .tiff, .color]
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func location(of info: NSDraggingInfo) -> CGPoint {
        convert(info.draggingLocation, from: nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onDragEntered(sender) else { return [] }
        return onDragUpdated(sender, location(of: sender))
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDragUpdated(sender, location(of: sender))
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragExited()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onPerformDrop(sender, location(of: sender))
    }
}
