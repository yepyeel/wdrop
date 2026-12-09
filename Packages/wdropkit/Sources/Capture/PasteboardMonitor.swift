import AppKit

/// 剪贴板监听（CB-01）。macOS 没有剪贴板变化的通知，只能定时检查 `changeCount`。
///
/// 只读取 `changeCount`，不读取剪贴板内容，不会触发系统的剪贴板访问提示。
/// 什么时候读取内容由调用方决定（CB-14）。
@MainActor
public final class PasteboardMonitor {
    /// 剪贴板变化时调用，参数是新的 `changeCount`。
    public var onChange: ((Int) async -> Void)?

    private let pasteboard: NSPasteboard
    private let activeInterval: Duration
    private let idleInterval: Duration
    private let idleThreshold: TimeInterval
    private let idleTime: () -> TimeInterval
    private var lastChangeCount: Int
    private var task: Task<Void, Never>?

    /// CB-01：用户活跃时每 `activeInterval` 检查一次；`idleThreshold` 秒没有键鼠操作后改为每 `idleInterval` 一次。
    /// - Parameter idleTime: 距离上一次键鼠操作的秒数，测试中可以替换。
    public init(
        pasteboard: NSPasteboard = .general, activeInterval: Duration = .milliseconds(500),
        idleInterval: Duration = .seconds(2), idleThreshold: TimeInterval = 60,
        idleTime: @escaping () -> TimeInterval = PasteboardMonitor.secondsSinceLastInput
    ) {
        self.pasteboard = pasteboard
        self.activeInterval = activeInterval
        self.idleInterval = idleInterval
        self.idleThreshold = idleThreshold
        self.idleTime = idleTime
        self.lastChangeCount = pasteboard.changeCount
    }

    public var isRunning: Bool { task != nil }

    /// 现在的检查间隔。
    var currentInterval: Duration {
        idleTime() >= idleThreshold ? idleInterval : activeInterval
    }

    /// 开始监听。开始之前已经在剪贴板中的内容不算变化。
    public func start() {
        guard task == nil else { return }
        lastChangeCount = pasteboard.changeCount
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.currentInterval else { return }
                do {
                    // 允许适度定时器合并，降低空闲唤醒频率；短周期测试保持毫秒级响应。
                    let tolerance = min(interval / 10, .milliseconds(200))
                    try await Task.sleep(for: interval, tolerance: tolerance)
                } catch {
                    // CB-12：stop() 取消等待时立即结束，不能再读取一次暂停后的内容。
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.checkForChange()
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    private func checkForChange() async {
        let changeCount = pasteboard.changeCount
        guard changeCount != lastChangeCount else { return }
        lastChangeCount = changeCount
        // CB-17：写临时文件时等待当前捕获完成，不能积累持有剪贴板大数据的回调任务。
        await onChange?(changeCount)
    }

    /// 距离用户上一次按键、移动或点击鼠标的秒数。
    public nonisolated static func secondsSinceLastInput() -> TimeInterval {
        // kCGAnyInputEventType
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }
}
