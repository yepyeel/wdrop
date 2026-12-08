import Core
import Foundation

/// SE-03：卡片区的筛选条件。每一项都是单选，nil 表示不限；区域由当前的标签决定。
public struct ItemFilter: Sendable, Hashable {
    public var kind: ItemKind?
    /// 只用于文件类条目（SH-22）。
    public var storage: StorageMode?
    /// 来源 App 的 Bundle ID。
    public var sourceApp: String?
    /// 分类键（PRD-03 §6）。
    public var category: String?
    /// 只看这个时间之后放进来的条目（今天 / 7 天 / 30 天）。
    public var since: Date?

    public init(
        kind: ItemKind? = nil, storage: StorageMode? = nil, sourceApp: String? = nil, category: String? = nil,
        since: Date? = nil
    ) {
        self.kind = kind
        self.storage = storage
        self.sourceApp = sourceApp
        self.category = category
        self.since = since
    }

    public var isEmpty: Bool { self == ItemFilter() }

    /// 有选项列表的几项筛选。
    enum Dimension {
        case kind, storage, sourceApp, category
    }
}

/// SE-03：筛选菜单中列出的选项，只有当前结果中存在的才列出，数量多的在前。
public struct ItemFacets: Sendable, Equatable {
    public struct Option<Value: Sendable & Equatable>: Sendable, Equatable {
        public let value: Value
        public let count: Int
    }

    public struct SourceApp: Sendable, Equatable {
        public let bundleID: String
        /// 记录时保存的 App 名称。
        public let name: String?
        public let count: Int
    }

    public var kinds: [Option<ItemKind>] = []
    public var storages: [Option<StorageMode>] = []
    public var sourceApps: [SourceApp] = []
    public var categories: [Option<String>] = []

    public init() {}
}
