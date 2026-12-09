import AppKit
import OSLog

/// SH-03：其他 App 中的系统拖拽进行时，检测鼠标晃动。
///
/// 用全局鼠标事件监听，只能收到其他 App 的事件，所以 wdrop 自己的拖拽不会触发。
/// 只有按下鼠标后拖拽剪贴板有了新内容，才算系统拖拽，此时才开始检测；拖动窗口、拖选文字都不会触发。
@MainActor
public final class DragShakeMonitor {
    /// 检测到晃动时调用，每次拖拽最多一次。
    public var onShake: (() -> Void)?
    /// 系统拖拽结束（松开鼠标）时调用。
    public var onDragEnd: (() -> Void)?

    private var detector: ShakeDetector
    private let dragPasteboard = NSPasteboard(name: .drag)
    private var monitor: Any?
    /// 按下鼠标时拖拽剪贴板的 `changeCount`，之后变化了才算开始系统拖拽。
    private var baselineChangeCount: Int?
    private var isDragging = false
    private var hasShaken = false
    #if DEBUG
        private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "wdropkit", category: "DragShake")
        private var dragStart: TimeInterval = 0
        private var sampleCount = 0
    #endif

    public init(configuration: ShakeDetector.Configuration = .medium) {
        detector = ShakeDetector(configuration: configuration)
    }

    public var isRunning: Bool { monitor != nil }

    public func start() {
        guard monitor == nil else { return }
        // 合并为单个全局事件监听，减少系统窗口服务的事件分发开销。
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
            [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch event.type {
                case .leftMouseDown: self.mouseDown()
                case .leftMouseDragged: self.mouseDragged(event)
                case .leftMouseUp: self.mouseUp()
                default: break
                }
            }
        }
        #if DEBUG
            logger.notice("start: monitors=\(self.monitor == nil ? 0 : 1)")
        #endif
    }

    public func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        mouseUp()
    }

    private func mouseDown() {
        baselineChangeCount = dragPasteboard.changeCount
        isDragging = false
        hasShaken = false
        detector.reset()
    }

    private func mouseDragged(_ event: NSEvent) {
        guard let baselineChangeCount, !hasShaken else { return }
        if !isDragging {
            // 拖拽剪贴板在拖动开始后才写入，所以每次拖动事件都检查，直到确认是系统拖拽
            guard dragPasteboard.changeCount != baselineChangeCount else { return }
            isDragging = true
            #if DEBUG
                dragStart = event.timestamp
                sampleCount = 0
                let types = dragPasteboard.types?.map(\.rawValue) ?? []
                logger.notice("drag start: types=\(types.joined(separator: ", "), privacy: .public)")
            #endif
        }

        #if DEBUG
            sampleCount += 1
            let previousReversal = detector.lastReversal
        #endif
        let isShake = detector.add(x: NSEvent.mouseLocation.x, time: event.timestamp)
        #if DEBUG
            if let reversal = detector.lastReversal, reversal != previousReversal {
                logger.notice(
                    """
                    reversal: stroke=\(Int(reversal.stroke)) at=\(Int((reversal.time - self.dragStart) * 1000))ms \
                    turnsInWindow=\(self.detector.turns.count) shake=\(isShake)
                    """
                )
            }
        #endif
        guard isShake else { return }
        hasShaken = true
        onShake?()
    }

    private func mouseUp() {
        baselineChangeCount = nil
        guard isDragging else { return }
        isDragging = false
        #if DEBUG
            let duration = Int((ProcessInfo.processInfo.systemUptime - dragStart) * 1000)
            logger.notice("drag end: duration=\(duration)ms samples=\(self.sampleCount) shaken=\(self.hasShaken)")
        #endif
        onDragEnd?()
    }
}
