import Core
import GRDB
import OSLog
import Observation

/// ST-24：所有集合和其中的条目数，Sheet 和管理窗口共用；数据库变化时自动更新。
@Observable
final class CollectionList {
    /// 按名称排列。
    private(set) var summaries: [ItemCollection.Summary] = [] {
        didSet {
            collectionByID = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0.collection) })
        }
    }
    /// D-87：条目的 rowID 和它显示颜色的集合。
    private var memberships: [Int64: ItemCollection.ID] = [:]
    @ObservationIgnored private let database: AppDatabase
    @ObservationIgnored private var collectionByID: [ItemCollection.ID: ItemCollection] = [:]
    @ObservationIgnored private var summariesObservation: Task<Void, Never>?
    @ObservationIgnored private var membershipsObservation: Task<Void, Never>?

    init(database: AppDatabase) {
        self.database = database
        summariesObservation = Task { [weak self] in
            do {
                for try await summaries in database.observeCollections() {
                    self?.summaries = summaries
                }
            } catch {
                Self.log(error)
            }
        }
        startMembershipsObservation()
    }

    deinit {
        summariesObservation?.cancel()
        membershipsObservation?.cancel()
    }

    /// SH-11：闲置无界面时暂停整库成员映射观察并释放内存，重新打开界面时立即恢复。
    func suspendIdleMemberships() {
        membershipsObservation?.cancel()
        membershipsObservation = nil
        memberships = [:]
    }

    func resumeMemberships() {
        guard membershipsObservation == nil else { return }
        startMembershipsObservation()
    }

    private func startMembershipsObservation() {
        let database = database
        membershipsObservation = Task { [weak self] in
            do {
                for try await memberships in database.observeCollectionMemberships() {
                    self?.memberships = memberships
                }
            } catch {
                Self.log(error)
            }
        }
    }

    private static func log(_ error: any Error) {
        guard !(error is CancellationError) else { return }
        Logger(subsystem: AppInfo.bundleIdentifier, category: "Collections")
            .error("observe collections failed: \(error.localizedDescription, privacy: .public)")
    }

    var collections: [ItemCollection] { summaries.map(\.collection) }

    func collection(id: ItemCollection.ID) -> ItemCollection? {
        _ = summaries
        return collectionByID[id]
    }

    /// D-87：库中的卡片显示哪个集合的颜色：正在看某个集合时是它，否则是条目最近加入的集合。
    /// 堆中的文件跟着堆走（ST-24：集合按整堆管理）。不在库中或不属于任何集合时返回 nil。
    func displayCollection(for item: Item, viewing current: ItemCollection?) -> ItemCollection? {
        guard item.zone == .library else { return nil }
        if let current { return current }
        _ = summaries
        return (item.parentRowID ?? item.rowID).flatMap { memberships[$0] }.flatMap { collectionByID[$0] }
    }

    /// SH-44：投放态中最近用过的集合排在前面。
    var recentlyUsed: [ItemCollection] {
        collections.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }
}
