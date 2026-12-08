import Core
import GRDB
import OSLog
import Observation

/// ST-24：所有集合和其中的条目数，Sheet 和管理窗口共用；数据库变化时自动更新。
@Observable
final class CollectionList {
    /// 按名称排列。
    private(set) var summaries: [ItemCollection.Summary] = []
    /// D-87：条目的 rowID 和它显示颜色的集合。
    private var memberships: [Int64: ItemCollection.ID] = [:]
    @ObservationIgnored private var observations: [Task<Void, Never>] = []

    init(database: AppDatabase) {
        observations = [
            Task { [weak self] in
                do {
                    for try await summaries in database.observeCollections() {
                        self?.summaries = summaries
                    }
                } catch {
                    Self.log(error)
                }
            },
            Task { [weak self] in
                do {
                    for try await memberships in database.observeCollectionMemberships() {
                        self?.memberships = memberships
                    }
                } catch {
                    Self.log(error)
                }
            },
        ]
    }

    deinit {
        for observation in observations {
            observation.cancel()
        }
    }

    private static func log(_ error: any Error) {
        guard !(error is CancellationError) else { return }
        Logger(subsystem: AppInfo.bundleIdentifier, category: "Collections")
            .error("observe collections failed: \(error.localizedDescription, privacy: .public)")
    }

    var collections: [ItemCollection] { summaries.map(\.collection) }

    func collection(id: ItemCollection.ID) -> ItemCollection? {
        summaries.first { $0.id == id }?.collection
    }

    /// D-87：库中的卡片显示哪个集合的颜色：正在看某个集合时是它，否则是条目最近加入的集合。
    /// 堆中的文件跟着堆走（ST-24：集合按整堆管理）。不在库中或不属于任何集合时返回 nil。
    func displayCollection(for item: Item, viewing current: ItemCollection?) -> ItemCollection? {
        guard item.zone == .library else { return nil }
        if let current { return current }
        return (item.parentRowID ?? item.rowID).flatMap { memberships[$0] }.flatMap(collection(id:))
    }

    /// SH-44：投放态中最近用过的集合排在前面。
    var recentlyUsed: [ItemCollection] {
        collections.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }
}
