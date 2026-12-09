import Core
import Foundation

/// CB-17：只有一条保存流水线。内存预算覆盖队列持有的 payload，不包含读取、整理和数据库的临时副本。
/// 磁盘积压开始后，后续记录也落盘，避免读取旧记录时又占满一份新的内存队列。
@MainActor
final class ClipboardSaveQueue {
    static let defaultMemoryBudget = 64 * 1_048_576

    struct Metrics: Sendable {
        var pendingCount = 0
        var memoryBytes = 0
        var diskBytes = 0
        var peakMemoryBytes = 0
        var peakDiskBytes = 0
        var spilledCount = 0
        /// 入站落盘和从磁盘读回的一条记录单独计数，不把短时工作集藏在 64 MiB 队列预算内。
        var ingressBytes = 0
        var activeReadBytes = 0
        var peakIngressBytes = 0
        var peakActiveReadBytes = 0
        var peakRetainedPayloadBytes = 0
    }

    private struct Pending: Sendable {
        let captureID: UUID
        let order: UInt64
        let capturedAt: Date
        let sensitive: Bool
        let bytes: Int
        var entry: ClipboardEntry?
        var directory: URL?
    }

    private let directory: URL?
    let memoryBudget: Int
    private let save: @Sendable (ClipboardEntry, Bool) async throws -> Void
    private let cleanupReceipt: @Sendable (UUID) async throws -> Void
    private let reconcileReceipts: @Sendable (Set<UUID>) async throws -> Void
    private var pending: [Pending] = []
    private var pendingHead = 0
    private var activeSpilledCount = 0
    private var nextOrder: UInt64 = 0
    private var saving: Task<Void, Never>?
    private var spillingOrder: UInt64?
    private var maintenanceActive = false
    private var maintenanceWaiters: [CheckedContinuation<Void, Never>] = []
    private var recovered = false
    private(set) var hasFailure = false {
        didSet { if hasFailure != oldValue { failureChanged?(hasFailure) } }
    }
    var failureChanged: ((Bool) -> Void)?
    var didDrain: (() -> Void)?
    var didSaveSensitive: (() -> Void)?
    private(set) var metrics = Metrics()
    private var policy: ClipboardPolicy

    /// 供测试核对逻辑出队后旧槽位是否已立即释放强引用，避免实际内存超出预算。
    var retainedEntryCountForTesting: Int {
        pending.count(where: { $0.entry != nil })
    }

    init(
        directory: URL?, memoryBudget: Int = defaultMemoryBudget, policy: ClipboardPolicy,
        save: @escaping @Sendable (ClipboardEntry, Bool) async throws -> Void,
        cleanupReceipt: @escaping @Sendable (UUID) async throws -> Void = { _ in },
        reconcileReceipts: @escaping @Sendable (Set<UUID>) async throws -> Void = { _ in }
    ) {
        self.directory = directory
        self.memoryBudget = max(0, memoryBudget)
        self.policy = policy
        self.save = save
        self.cleanupReceipt = cleanupReceipt
        self.reconcileReceipts = reconcileReceipts
    }

    /// 必须在接受新的捕获前完成；否则恢复的旧记录可能覆盖较新复制的时间（CB-04、CB-05）。
    func recover() async {
        await acquireMaintenance()
        defer { releaseMaintenance() }
        await saving?.value
        do {
            try await recoverPending()
            try await prunePending(now: .now)
        } catch {
            hasFailure = true
        }
    }

    /// 调用方等待落盘完成后才读取下一次剪贴板，不为每次捕获创建一个持有大数据的等待任务。
    func append(_ entry: ClipboardEntry) async {
        await acquireMaintenance()
        defer { releaseMaintenance() }
        let bytes = entry.pendingPayloadBytes
        let order = nextOrder
        nextOrder += 1
        let shouldSpill =
            bytes > max(0, memoryBudget - metrics.memoryBytes)
            || activeSpilledCount > 0
        pending.append(
            Pending(
                captureID: entry.item.id, order: order, capturedAt: entry.item.createdAt,
                sensitive: entry.item.isSensitive,
                bytes: bytes, entry: entry))
        // 临时入站记录在写盘期间仍由调用栈持有；成功后才释放，失败绝不丢弃。
        if shouldSpill {
            do {
                try await spill(order: order)
            } catch {
                // CB-17：最多保留这一条已捕获但未能落盘的内容，并暂停新捕获。
                hasFailure = true
            }
        }
        refreshMetrics()
    }

    func retry() async {
        await acquireMaintenance()
        defer { releaseMaintenance() }
        await saving?.value
        do {
            try await recoverPending()
            try await prunePending(now: .now)
            // CB-17：失败时保留的一条可能大于整个预算。先让它落盘，不能每点一次重试就
            // 继续接受一条大数据，让未消化的超额内容反复累加。
            while metrics.memoryBytes > memoryBudget,
                let overflow = pending[pendingHead...].last(where: { $0.entry != nil })
            {
                try await spill(order: overflow.order)
            }
            // 恢复、清理和预算恢复成功之后才允许 recorder 继续捕获。
            hasFailure = false
        } catch {
            hasFailure = true
        }
    }

    /// 只在维护屏障内调用。写失败时 entry 留在内存，成功之后才换成磁盘引用。
    private func spill(order: UInt64) async throws {
        guard let index = pending[pendingHead...].firstIndex(where: { $0.order == order }),
            let entry = pending[index].entry
        else { return }
        let bytes = pending[index].bytes
        spillingOrder = order
        metrics.ingressBytes = bytes
        refreshMetrics()
        defer {
            spillingOrder = nil
            metrics.ingressBytes = 0
            refreshMetrics()
        }
        let url = try await ClipboardPendingStore.write(entry, order: order, in: directory)
        // maintenance 屏障阻止保存任务取走尚未落盘的条目，也阻止 clear/prune 同时删它。
        let updatedIndex = pending[pendingHead...].firstIndex(where: { $0.order == order })!
        if pending[updatedIndex].directory == nil {
            activeSpilledCount += 1
        }
        pending[updatedIndex].directory = url
        pending[updatedIndex].entry = nil
        metrics.spilledCount += 1
    }

    /// CB-15、CB-30：即使数据库出错停在队首，过期的敏感内容也不能无限留在临时目录。
    func prune(policy: ClipboardPolicy, now: Date = .now) async throws {
        await acquireMaintenance()
        defer { releaseMaintenance() }
        self.policy = policy
        await saving?.value
        try await recoverPending()
        try await prunePending(now: now)
    }

    /// 清空先等待当前写入，再删临时内容，最后清数据库；成功后没有旧记录能在重启时复活。
    func clear(since date: Date?, clearDatabase: @Sendable () async throws -> Void) async throws {
        await acquireMaintenance()
        defer { releaseMaintenance() }
        await saving?.value
        do {
            if !recovered, date == nil {
                // 损坏的 manifest 不能让“清空全部”假成功；全部清空无需读取日期或内容。
                try await ClipboardPendingStore.removeAll(in: directory)
                pending.removeAll()
                pendingHead = 0
                activeSpilledCount = 0
                nextOrder = 0
                recovered = true
                // 文件已删除：回收失败最多留下不含内容的 UUID，下次启动再对账。
                try? await reconcileReceipts([])
            } else {
                // 范围清空需要可信的捕获日期；恢复失败就明确报错，保留无法判定的文件。
                try await recoverPending()
                try await removePending(where: { date == nil || $0.capturedAt >= date! })
            }
            refreshMetrics()
            try await clearDatabase()
        } catch {
            hasFailure = true
            throw error
        }
    }

    private func recoverPending() async throws {
        guard !recovered else { return }
        let records = try await ClipboardPendingStore.recover(in: directory)
        // 只有整个目录检查成功才更新队列；重试不会把一半结果追加两次。
        pending.append(
            contentsOf: records.map {
                Pending(
                    captureID: $0.captureID, order: $0.order, capturedAt: $0.capturedAt, sensitive: $0.sensitive,
                    bytes: $0.bytes, directory: $0.directory)
            })
        activeSpilledCount += records.count
        nextOrder = (records.map(\.order).max().map { $0 + 1 }) ?? 0
        recovered = true
        refreshMetrics()
        // 只在完整读取目录后对账；损坏或读取失败时不能误删尚有临时内容对应的完成标记。
        try? await reconcileReceipts(Set(records.map(\.captureID)))
    }

    private func prunePending(now: Date) async throws {
        try await removePending(where: { record in
            if let retention = policy.retention, record.capturedAt < now.addingTimeInterval(-retention) {
                return true
            }
            if record.sensitive, let retention = policy.sensitiveRetention,
                record.capturedAt < now.addingTimeInterval(-retention)
            {
                return true
            }
            return false
        })
    }

    /// 仅在维护屏障内调用；磁盘删除失败时不从队列移除，也不假报清理成功。
    private func removePending(where matches: (Pending) -> Bool) async throws {
        defer { refreshMetrics() }
        let orders = pending[pendingHead...].filter(matches).map(\.order)
        for order in orders {
            guard let index = pending[pendingHead...].firstIndex(where: { $0.order == order }) else { continue }
            let hadDirectory = pending[index].directory != nil
            if let url = pending[index].directory {
                do { try await ClipboardPendingStore.remove(url) } catch {
                    hasFailure = true
                    throw error
                }
                try? await cleanupReceipt(pending[index].captureID)
            }
            if hadDirectory { activeSpilledCount = max(0, activeSpilledCount - 1) }
            removePendingAt(index)
        }
    }

    private func removePendingAt(_ index: Int) {
        if index == pendingHead {
            // 立即释放已出队槽位持有的剪贴板内容（含大图与敏感数据），防止逻辑出队后仍滞留超过内存预算。
            pending[index].entry = nil
            pending[index].directory = nil
            pendingHead += 1
            if pendingHead == pending.count {
                pending.removeAll(keepingCapacity: false)
                pendingHead = 0
            } else if pendingHead >= 64 && pendingHead * 2 >= pending.count {
                pending.removeFirst(pendingHead)
                pendingHead = 0
            }
        } else {
            pending.remove(at: index)
        }
    }

    /// FIFO 维护锁跨越 await；只用一个计数挡住 worker 并不能防止两次清理删同一个文件。
    private func acquireMaintenance() async {
        if maintenanceActive {
            await withCheckedContinuation { maintenanceWaiters.append($0) }
        } else {
            maintenanceActive = true
        }
    }

    private func releaseMaintenance() {
        if !maintenanceWaiters.isEmpty {
            maintenanceWaiters.removeFirst().resume()
        } else {
            maintenanceActive = false
            startSaving()
        }
    }

    private func startSaving() {
        guard recovered, !hasFailure, !maintenanceActive, saving == nil, pendingHead < pending.count else {
            return
        }
        saving = Task { [weak self] in
            guard let self else { return }
            while !hasFailure, !maintenanceActive, pendingHead < pending.count {
                let next = pending[pendingHead]
                metrics.activeReadBytes = next.entry == nil ? next.bytes : 0
                refreshMetrics()
                do {
                    try await Self.persist(next, policy: policy, save: save, cleanupReceipt: cleanupReceipt)
                    if let index = pending[pendingHead...].firstIndex(where: { $0.order == next.order }) {
                        if pending[index].directory != nil {
                            activeSpilledCount = max(0, activeSpilledCount - 1)
                        }
                        removePendingAt(index)
                    }
                    if next.sensitive { didSaveSensitive?() }
                    refreshMetrics()
                } catch {
                    hasFailure = true
                }
                metrics.activeReadBytes = 0
                refreshMetrics()
            }
            saving = nil
            if pendingHead >= pending.count { didDrain?() }
        }
    }

    @concurrent
    private static func persist(
        _ pending: Pending, policy: ClipboardPolicy,
        save: @Sendable (ClipboardEntry, Bool) async throws -> Void,
        cleanupReceipt: @Sendable (UUID) async throws -> Void
    ) async throws {
        let now = Date.now
        let expired =
            policy.retention.map { pending.capturedAt < now.addingTimeInterval(-$0) } == true
            || (pending.sensitive
                && policy.sensitiveRetention.map { pending.capturedAt < now.addingTimeInterval(-$0) } == true)
        if !expired {
            let entry: ClipboardEntry
            if let memory = pending.entry {
                entry = memory
            } else if let directory = pending.directory {
                entry = try ClipboardPendingStore.read(directory)
            } else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try await save(entry, pending.directory != nil)
        }
        if let directory = pending.directory {
            try await ClipboardPendingStore.remove(directory)
            // DB 成功但删除临时文件失败时保留 receipt；文件删成功后回收失败不再重放已经删掉的文件。
            try? await cleanupReceipt(pending.captureID)
        }
    }

    func waitUntilSettled() async {
        await acquireMaintenance()
        releaseMaintenance()
        await saving?.value
    }

    private func refreshMetrics() {
        let active = pending[pendingHead...]
        metrics.pendingCount = active.count
        var memory = 0
        var disk = 0
        for item in active {
            if item.entry != nil && item.order != spillingOrder {
                memory += item.bytes
            }
            if item.directory != nil {
                disk += item.bytes
            }
        }
        metrics.memoryBytes = memory
        metrics.diskBytes = disk
        metrics.peakMemoryBytes = max(metrics.peakMemoryBytes, metrics.memoryBytes)
        metrics.peakDiskBytes = max(metrics.peakDiskBytes, metrics.diskBytes)
        metrics.peakIngressBytes = max(metrics.peakIngressBytes, metrics.ingressBytes)
        metrics.peakActiveReadBytes = max(metrics.peakActiveReadBytes, metrics.activeReadBytes)
        metrics.peakRetainedPayloadBytes = max(
            metrics.peakRetainedPayloadBytes, metrics.memoryBytes + metrics.ingressBytes + metrics.activeReadBytes)
    }
}

extension ClipboardEntry {
    /// 计算数据和文本的实际字节；容器、对象头和数据库临时副本不属于 payload 预算。
    var pendingPayloadBytes: Int {
        representations.reduce(0) { $0 + $1.data.count + $1.type.utf8.count }
            + ([item] + files).reduce(0) {
                $0 + $1.title.utf8.count + $1.searchText.utf8.count + ($1.bookmark?.count ?? 0)
                    + ($1.lastKnownPath?.utf8.count ?? 0) + ($1.sourceApp?.utf8.count ?? 0)
                    + ($1.sourceAppName?.utf8.count ?? 0)
            }
    }
}

/// CB-17：独立二进制 payload 避免 JSON/base64 把大图片再复制、膨胀。目录重命名是提交点。
private enum ClipboardPendingStore {
    struct Format: Codable {
        let itemIndex: Int
        let type: String
    }
    struct Manifest: Codable {
        let version: Int
        let order: UInt64
        let item: Item
        let files: [Item]
        let formats: [Format]
        let bytes: Int
    }
    struct Record: Sendable {
        let directory: URL
        let captureID: UUID
        let order: UInt64
        let capturedAt: Date
        let sensitive: Bool
        let bytes: Int
    }

    @concurrent
    static func write(_ entry: ClipboardEntry, order: UInt64, in root: URL?) async throws -> URL {
        guard let root else { throw CocoaError(.fileWriteNoPermission) }
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let identifier = UUID().uuidString
        let temporary = root.appending(path: ".\(identifier).writing", directoryHint: .isDirectory)
        let destination = root.appending(path: "\(identifier).pending", directoryHint: .isDirectory)
        try manager.createDirectory(
            at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for (index, format) in entry.representations.enumerated() {
                let url = temporary.appending(path: "\(index).data")
                guard manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let file = try FileHandle(forWritingTo: url)
                do {
                    try file.write(contentsOf: format.data)
                    try file.synchronize()
                    try file.close()
                } catch {
                    try? file.close()
                    throw error
                }
            }
            let manifest = Manifest(
                version: 1, order: order, item: entry.item, files: entry.files,
                formats: entry.representations.map { Format(itemIndex: $0.itemIndex, type: $0.type) },
                bytes: entry.pendingPayloadBytes)
            let url = temporary.appending(path: "manifest.json")
            let data = try JSONEncoder().encode(manifest)
            guard manager.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let file = try FileHandle(forWritingTo: url)
            try file.synchronize()
            try file.close()
            try manager.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    @concurrent
    static func recover(in root: URL?) async throws -> [Record] {
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return [] }
        var records: [Record] = []
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if url.lastPathComponent.hasPrefix("."), url.pathExtension == "writing" {
                // 未完成的临时写入不是已提交记录，不能无限残留敏感内容。
                try FileManager.default.removeItem(at: url)
            } else if url.pathExtension == "pending" {
                let manifest = try manifest(at: url)
                records.append(
                    Record(
                        directory: url, captureID: manifest.item.id, order: manifest.order,
                        capturedAt: manifest.item.createdAt,
                        sensitive: manifest.item.isSensitive, bytes: manifest.bytes))
            }
        }
        return records.sorted { $0.order < $1.order }
    }

    static func read(_ directory: URL) throws -> ClipboardEntry {
        let manifest = try manifest(at: directory)
        let formats = try manifest.formats.enumerated().map { index, format in
            Representation.Content(
                itemIndex: format.itemIndex, type: format.type,
                data: try Data(contentsOf: directory.appending(path: "\(index).data"), options: .mappedIfSafe))
        }
        return ClipboardEntry(item: manifest.item, representations: formats, files: manifest.files)
    }

    private static func manifest(at directory: URL) throws -> Manifest {
        let manifest = try JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: directory.appending(path: "manifest.json")))
        guard manifest.version == 1, manifest.bytes >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        return manifest
    }

    @concurrent
    static func remove(_ directory: URL) async throws {
        try FileManager.default.removeItem(at: directory)
    }

    @concurrent
    static func removeAll(in root: URL?) async throws {
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return }
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if url.pathExtension == "pending"
                || (url.lastPathComponent.hasPrefix(".") && url.pathExtension == "writing")
            {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
