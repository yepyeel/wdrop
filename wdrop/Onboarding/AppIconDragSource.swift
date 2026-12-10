import AppKit
import OSLog
import SwiftUI

/// 可以拖进系统设置权限列表的 wdrop 图标（OB-02、D-71）。
struct AppIconDragSource: NSViewRepresentable {
    func makeNSView(context: Context) -> AppIconDragView {
        AppIconDragView()
    }

    func updateNSView(_ nsView: AppIconDragView, context: Context) {}
}

/// 用 AppKit 的拖拽会话：卡片在非激活面板中，第一次按下就要能拖，系统设置也要留在前台。
final class AppIconDragView: NSView, NSDraggingSource {
    /// 按下鼠标后移动超过这个距离才算开始拖。
    private static let dragThreshold: CGFloat = 4
    private static let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Onboarding")

    #if DEBUG
        /// 调试命令用：真实地拖一次，但不让任何目标接收，松手时什么都不会发生。
        static var debugRefusesDrop = false
    #endif

    private let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    private var mouseDownEvent: NSEvent?
    /// 拖动期间不接收鼠标事件的窗口。卡片可能在拖动途中收起，那时这个视图已经不在窗口里，结束时仍要恢复它。
    private var passthroughWindow: NSWindow?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(AppInfo.name)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        icon.draw(in: bounds)
    }

    // 系统设置在前台，wdrop 没有激活：不接受第一次点击就要点两下才能拖
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var mouseDownCanMoveWindow: Bool { false }

    // 面板不是 key window，`resetCursorRects` 不生效，要用一直生效的跟踪区域
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.openHand.set()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseDownEvent else { return }
        let distance = hypot(
            event.locationInWindow.x - mouseDownEvent.locationInWindow.x,
            event.locationInWindow.y - mouseDownEvent.locationInWindow.y)
        guard distance > Self.dragThreshold else { return }
        self.mouseDownEvent = nil

        let item = NSDraggingItem(pasteboardWriter: AppBundlePasteboardWriter(url: Bundle.main.bundleURL))
        item.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [item], event: mouseDownEvent, source: self)
    }

    // MARK: - NSDraggingSource

    /// 只允许拷贝：拖到废纸篓或按住 ⌘ 拖动时都不能把 App 本身移走。
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        #if DEBUG
            if Self.debugRefusesDrop { return [] }
        #endif
        return context == .outsideApplication ? .copy : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        beginPassthrough()
        Self.logger.notice("guide drag began")
    }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) {
        endPassthrough()
        Self.logger.notice("guide drag ended: operation=\(operation.rawValue)")
    }

    /// 卡片的透明边距压在系统设置窗口的底部，拖动时让出来，不挡住列表。
    func beginPassthrough() {
        passthroughWindow = window
        passthroughWindow?.ignoresMouseEvents = true
    }

    func endPassthrough() {
        passthroughWindow?.ignoresMouseEvents = false
        passthroughWindow = nil
    }
}

/// 拖出 App 的格式和访达拖出文件时一样：只有文件 URL 时，系统设置的列表可能不接收。
private final class AppBundlePasteboardWriter: NSObject, NSPasteboardWriting {
    private static let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let promisedFileURL = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")

    private let url: URL

    init(url: URL) {
        self.url = url
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.fileURL, .URL, Self.filenames, Self.promisedFileURL, .string]
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .fileURL, .URL, Self.promisedFileURL: url.absoluteString
        case Self.filenames: [url.path(percentEncoded: false)]
        case .string: url.path(percentEncoded: false)
        default: nil
        }
    }
}
