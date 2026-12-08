import AppKit
import Core
import OSLog
import Storage

/// PRD-02 §10：磁盘断开/重连立即检查所有区域的引用，不依赖卡片重新创建或重启 App。
final class ReferenceHealthMonitor {
    private let checkReferences: @Sendable () async throws -> Void
    private let center: NotificationCenter
    private var observers: [any NSObjectProtocol] = []
    private var refreshTask: Task<Void, Never>?
    private var needsRefresh = false
    private static let logger = Logger(subsystem: AppIdentity.bundleID, category: "ReferenceHealth")

    convenience init(library: Library, center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.init(center: center) {
            try await Task.detached { try library.checkAllReferences() }.value
        }
    }

    init(center: NotificationCenter, checkReferences: @escaping @Sendable () async throws -> Void) {
        self.checkReferences = checkReferences
        self.center = center
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
        }
    }

    isolated deinit {
        for observer in observers { center.removeObserver(observer) }
        refreshTask?.cancel()
    }

    func refresh() {
        needsRefresh = true
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                needsRefresh = false
                do {
                    try await checkReferences()
                } catch {
                    Self.logger.error("reference refresh failed: \(error.localizedDescription, privacy: .private)")
                }
                // 检查过程中再次挂载/卸载时再查一轮；不能让断开前的迟到结果成为最终状态。
            } while needsRefresh && !Task.isCancelled
            refreshTask = nil
        }
    }
}
