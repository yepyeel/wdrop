import AppKit
import Core
import OSLog
import Observation

/// 剪贴板记录（PRD-04 §3、§4）：发现剪贴板变化后，按隐私规则读取内容，在后台整理、去重并保存到数据库。
///
/// 界面通过数据库的变化看到新条目，不需要这里通知。
@MainActor
@Observable
public final class ClipboardRecorder {
    /// 暂停记录到什么时候（CB-12）。`.distantFuture` 表示直到手动恢复；nil 表示没有暂停。
    public private(set) var pausedUntil: Date?

    /// 系统不允许 wdrop 读取剪贴板（CB-14）。
    public private(set) var isAccessDenied = false

    /// CB-17：已有内容仍在队列中；磁盘或数据库写入失败时暂停新捕获，等待用户重试。
    public private(set) var hasPendingSaveFailure = false

    public var isPaused: Bool { pausedUntil != nil }

    /// 设置中的「记录剪贴板」（PRD-04 §8）。关闭后不再检查剪贴板，已有的记录保留。
    public var isEnabled = true {
        didSet { updateMonitor() }
    }

    /// 改小保留时间、条数上限、总大小上限或敏感内容的保留时间后，立即按新的规则清理（CB-30、CB-31、CB-32、CB-15）。
    public var policy: ClipboardPolicy {
        didSet {
            if isStarted,
                policy.retention != oldValue.retention || policy.maximumItemCount != oldValue.maximumItemCount
                    || policy.maximumTotalSize != oldValue.maximumTotalSize
                    || policy.sensitiveRetention != oldValue.sensitiveRetention
            {
                trimHistory()
            }
        }
    }

    /// 没有新的复制时也定期清理，敏感内容才能按时删除（CB-15）。
    static let trimInterval: Duration = .seconds(10 * 60)

    /// CB-15、CB-30：历史自动清理、手动清空或条目被自动判为敏感后回调，用于同步对账清理磁盘缩略图缓存。
    @ObservationIgnored public var onHistoryDidTrim: (@Sendable () async -> Void)?

    @ObservationIgnored private let database: AppDatabase
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let ownBundleID: String
    @ObservationIgnored private let monitor: PasteboardMonitor
    @ObservationIgnored private var isStarted = false
    /// 睡眠、锁屏、切换到其他用户时暂停检查（CB-01）。
    @ObservationIgnored private var isSuspended = false
    @ObservationIgnored private var resumeTask: Task<Void, Never>?
    @ObservationIgnored private var trimTask: Task<Void, Never>?
    @ObservationIgnored private let saveQueue: ClipboardSaveQueue
    @ObservationIgnored private var isReady = false
    @ObservationIgnored private var isClearingHistory = false
    @ObservationIgnored private var captureGeneration = 0
    @ObservationIgnored private var captureInFlight = false
    @ObservationIgnored private var historyMaintenance: Task<Void, Never>?
    @ObservationIgnored private var needsTrim = false
    @ObservationIgnored private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    @ObservationIgnored private let logger = Logger(subsystem: AppIdentity.bundleID, category: "Clipboard")

    public init(
        database: AppDatabase, pasteboard: NSPasteboard = .general, ownBundleID: String,
        policy: ClipboardPolicy = ClipboardPolicy(), pendingDirectory: URL? = nil
    ) {
        self.database = database
        self.pasteboard = pasteboard
        self.ownBundleID = ownBundleID
        self.policy = policy
        saveQueue = ClipboardSaveQueue(
            directory: pendingDirectory, policy: policy,
            save: { entry, wasSpilled in try await Self.save(entry, to: database, wasSpilled: wasSpilled) },
            cleanupReceipt: { @concurrent captureID in
                try database.removePendingClipboardReceipt(captureID: captureID)
            },
            reconcileReceipts: { @concurrent captureIDs in
                try database.reconcilePendingClipboardReceipts(keeping: captureIDs)
            })
        monitor = PasteboardMonitor(pasteboard: pasteboard)
        monitor.onChange = { [weak self] _ in await self?.record() }
        saveQueue.failureChanged = { [weak self] failed in
            self?.hasPendingSaveFailure = failed
            self?.updateMonitor()
        }
        saveQueue.didDrain = { [weak self] in self?.trimHistory() }
        saveQueue.didSaveSensitive = { [weak self] in
            // CB-15：重复复制时旧记录可能被自动改判为敏感，立即触发缩略图对账清理。
            guard let onTrim = self?.onHistoryDidTrim else { return }
            Task.detached(priority: .utility) { await onTrim() }
        }
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        // CB-14：系统将来开启剪贴板访问提示后，用户拒绝时不再读取。
        // macOS 15.4 之前没有剪贴板访问控制，视为允许。
        if #available(macOS 15.4, *) {
            isAccessDenied = pasteboard.accessBehavior == .alwaysDeny
        }
        observeSystemState()
        updateMonitor()
        // 启动时清理一次超出保留策略的旧条目，之后定期清理
        trimTask = Task { [weak self] in
            await self?.saveQueue.recover()
            self?.isReady = true
            self?.updateMonitor()
            while !Task.isCancelled {
                self?.trimHistory()
                try? await Task.sleep(for: Self.trimInterval)
            }
        }
    }

    public func stop() {
        isStarted = false
        trimTask?.cancel()
        trimTask = nil
        for (center, observer) in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
        updateMonitor()
    }

    // MARK: - 暂停（CB-12）

    /// 暂停记录；`duration` 为 nil 时直到手动恢复。暂停期间复制的内容恢复后也不会记录。
    public func pause(for duration: Duration?) {
        resumeTask?.cancel()
        if let duration {
            pausedUntil = .now.addingTimeInterval(TimeInterval(duration.components.seconds))
            resumeTask = Task { [weak self] in
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
                self?.resume()
            }
        } else {
            pausedUntil = .distantFuture
        }
        updateMonitor()
    }

    public func resume() {
        resumeTask?.cancel()
        resumeTask = nil
        pausedUntil = nil
        updateMonitor()
    }

    /// CB-17：不重新读取当前剪贴板，只重试原先已捕获的内容。
    public func retryPendingSaves() {
        Task { [weak self] in
            await self?.saveQueue.retry()
            self?.updateMonitor()
        }
    }

    /// CB-13、CB-17：清空同时覆盖尚未写入数据库的内容，避免稍后保存或重启恢复时重新出现。
    public func clearHistory(since date: Date?) async throws {
        guard !isClearingHistory else { throw CocoaError(.userCancelled) }
        isClearingHistory = true
        captureGeneration += 1
        updateMonitor()
        defer {
            isClearingHistory = false
            updateMonitor()
        }
        let database = database
        try await saveQueue.clear(since: date) { @concurrent in
            try database.clearClipboardHistory(since: date)
        }
        if let onHistoryDidTrim {
            await onHistoryDidTrim()
        }
    }

    /// 只在需要时检查剪贴板：重新开始检查时，期间的变化不算新内容。
    private func updateMonitor() {
        if canRecord {
            monitor.start()
        } else {
            monitor.stop()
        }
    }

    private var canRecord: Bool {
        isStarted && isReady && isEnabled && !isPaused && !isSuspended && !isAccessDenied
            && !hasPendingSaveFailure && !isClearingHistory
    }

    // MARK: - 记录

    private func record() async {
        // CB-01、CB-12：回调到达时再次检查，暂停、停止或锁屏后的延迟回调不能读取内容。
        guard canRecord, !captureInFlight else { return }
        captureInFlight = true
        defer { captureInFlight = false }
        let generation = captureGeneration
        let capturedAt = Date.now
        guard let entry = await readEntry(at: capturedAt), generation == captureGeneration else { return }
        await saveQueue.append(entry)
        trimHistory()
    }

    /// 单独的作用域让原始剪贴板格式在整理后离开调用栈，排队或写临时文件时不再持有超限原图。
    private func readEntry(at date: Date) async -> ClipboardEntry? {
        let reading = ClipboardSnapshot.read(
            from: pasteboard, policy: policy, ownBundleID: ownBundleID,
            sourceApp: NSWorkspace.shared.frontmostApplication)
        guard case .snapshot(let snapshot) = reading else {
            if case .skipped(let reason) = reading {
                logger.debug("skipped: \(String(describing: reason), privacy: .public)")
            }
            return nil
        }
        return await Self.prepare(snapshot, at: date)
    }

    /// 在后台整理和保存：哈希、创建书签、写数据库都不阻塞界面（PRD-00 §13）。
    @concurrent
    private static func prepare(_ snapshot: ClipboardSnapshot, at date: Date) async -> ClipboardEntry? {
        ClipboardEntry(snapshot, at: date)
    }

    @concurrent
    private static func save(_ entry: ClipboardEntry, to database: AppDatabase, wasSpilled: Bool) async throws {
        if wasSpilled {
            try database.savePendingClipboardItem(
                entry.item, representations: entry.representations, files: entry.files)
        } else {
            try database.saveClipboardItem(
                entry.item, representations: entry.representations, files: entry.files, preservingNewerCopies: true)
        }
    }

    private func trimHistory() {
        needsTrim = true
        guard historyMaintenance == nil else { return }
        historyMaintenance = Task { [weak self] in
            while let self, needsTrim {
                needsTrim = false
                let policy = policy
                do {
                    try await saveQueue.prune(policy: policy)
                    let deleted = try await Self.trimInBackground(database, policy: policy)
                    if deleted > 0, let onHistoryDidTrim {
                        await onHistoryDidTrim()
                    }
                } catch {
                    logger.error("clipboard cleanup failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            self?.historyMaintenance = nil
        }
    }

    @concurrent
    private static func trimInBackground(_ database: AppDatabase, policy: ClipboardPolicy) async throws -> Int {
        try trim(database, policy: policy)
    }

    private nonisolated static func trim(_ database: AppDatabase, policy: ClipboardPolicy) throws -> Int {
        try database.trimClipboardHistory(
            olderThan: policy.retention.map { Date.now.addingTimeInterval(-$0) },
            keepingAtMost: policy.maximumItemCount,
            sensitiveOlderThan: policy.sensitiveRetention.map { Date.now.addingTimeInterval(-$0) },
            totalSizeAtMost: policy.maximumTotalSize,
            purgingDeletedBefore: Date.now.addingTimeInterval(-policy.undoPeriod))
    }

    // MARK: - 系统状态

    /// CB-01：睡眠、关闭屏幕、锁屏、切换到其他用户时暂停检查，恢复后继续。
    private func observeSystemState() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let events: [(NotificationCenter, String, Bool)] = [
            (workspace, NSWorkspace.willSleepNotification.rawValue, true),
            (workspace, NSWorkspace.didWakeNotification.rawValue, false),
            (workspace, NSWorkspace.sessionDidResignActiveNotification.rawValue, true),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification.rawValue, false),
            (distributed, "com.apple.screenIsLocked", true),
            (distributed, "com.apple.screenIsUnlocked", false),
        ]
        for (center, name, suspends) in events {
            let observer = center.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSuspended = suspends
                    self?.updateMonitor()
                }
            }
            observers.append((center, observer))
        }
    }
}
