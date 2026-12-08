import Foundation
import GRDB

/// 统一条目模型（PRD-00 §8，D-08）：剪贴板、暂存、库中的东西都是条目，由区域和存储方式两个独立维度描述。
///
/// 剪贴板内容的多种格式（PRD-00 §8.2 的 `representations`）存在单独的表里，见 `Representation`。
public struct Item: Codable, Equatable, Identifiable, Sendable {
    /// 表内的整数主键。全文索引（外部内容表）和 `parentRowID` 引用它，插入前为 nil。
    public internal(set) var rowID: Int64?
    /// 对外的标识（PRD-00 §8.2 的 `id`），为将来的同步预留，插入前就已确定。
    public var id: UUID
    public var zone: Zone
    public var storage: StorageMode
    public var kind: ItemKind
    /// 显示名：文件名、文本首行、链接标题等；用户重命名后是用户起的名称（ST-25）。
    public var title: String
    /// 用于全文检索的文本：文本内容、正文摘录等（SE-02）。图片中识别出的文字单独保存在 `recognizedText`。
    public var searchText: String

    /// 分类键：开启 Jev 时由 Jev 给出，或由用户手动设置（PRD-03）。
    public var category: String?
    public var categorySource: CategorySource?
    /// Jev 返回的置信度。
    public var categoryConfidence: Double?
    /// 实际应答的模型版本。
    public var categoryModel: String?

    /// 引用条目的文件书签（PRD-02 §2.2）。
    public var bookmark: Data?
    /// 引用条目最后已知的路径。
    public var lastKnownPath: String?
    /// 副本 / 剪切条目在内容库中的 SHA-256（ST-50）。
    public var blobHash: String?
    public var byteSize: Int64?
    /// 剪切条目的原路径，用于「放回原处」（PRD-02 §9）。
    public var originalPath: String?
    /// 一次拖入多个文件形成「堆」时，子条目指向堆（ST-05）。
    public var parentRowID: Int64?

    /// 来源 App 的 Bundle ID（CB-04），或 Agent 的来源标识（PRD-05 §9）。
    public var sourceApp: String?
    /// 来源 App 的显示名，记录时保存下来，供搜索使用（SE-02）。
    public var sourceAppName: String?
    /// 来源网址，如从网页复制的图片。
    public var sourceURL: URL?

    /// 引用健康状态，只有引用条目才有（PRD-02 §10）。
    public var health: ReferenceHealth?
    /// 剪贴板中的敏感内容（CB-15）。
    public var isSensitive: Bool
    /// 用户手动指定的敏感状态（D-36）；nil 表示使用自动识别，去重时不能覆盖用户的选择。
    public var sensitivityOverride: Bool?
    /// 剪贴板内容的指纹，用于去重（CB-05）：同样的内容再复制一次时，把原条目移到最前。
    public var contentHash: String?
    /// 内容超过单条大小上限，只保存了预览和纯文本（CB-06）。
    public var isPreviewOnly: Bool
    /// 一次拖入或复制的多个文件组成的堆（ST-05），其中的文件是它的子条目。
    public var isStack: Bool
    /// 文件类条目的正文摘录写回 `searchText` 的时间（SE-02、PRD-03 §5.2）；没有提取过时为 nil。
    public var extractedAt: Date?
    /// 图片中识别出的文字（SE-07），只用于搜索：不算正文摘录，不发送给分类服务。
    public var recognizedText: String?
    /// 图片做过文字识别的时间（SE-07）；没有文字、读不到图片也记下，没有识别过时为 nil。
    public var recognizedAt: Date?
    /// 自动分类处理完的时间（PRD-03 §5.4、§5.5）：分类成功、置信度太低、请求失败都算，之后不再自动分类。
    public var classifiedAt: Date?
    /// 置信度低于阈值时最可能的分类，不当作分类显示，留给「可能是：…」的建议（PRD-03 §5.4，P1）。
    public var categorySuggestion: String?
    /// JV-10、JV-21：持久化请求标识，隔离重新排队前的旧响应。
    public var classificationRequest: String?
    public var classificationForcesRequest: Bool = false
    /// 链接获取过网页标题和网站图标的时间（CB-09）；获取失败也记下，之后不再获取。
    public var linkFetchedAt: Date?
    /// 用户重命名过（ST-25）：文件被移动或改名、获取到网页标题时，都不再自动改标题。
    public var isRenamed: Bool

    public var createdAt: Date
    /// 放进 wdrop 的时间，为 nil 时等于 `createdAt`。粘贴后移到最前（CB-24）、钉住到库（D-90）等只为排序或保留期限改
    /// `createdAt` 的操作先在这里记下原来的时间；智能分类按它判断是不是开启之后放进来的条目（D-46）。
    public var addedAt: Date?
    public var lastUsedAt: Date
    public var useCount: Int
    /// 暂存条目的过期时间（ST-11）。
    public var expiresAt: Date?
    /// 进入「最近删除」的时间（ST-23）。
    public var deletedAt: Date?
    /// 预留给将来的同步，第一版不使用（D-02）。
    public var syncVersion: Int

    public init(
        id: UUID = UUID(),
        zone: Zone,
        storage: StorageMode = .copy,
        kind: ItemKind,
        title: String,
        searchText: String = "",
        sourceApp: String? = nil,
        sourceAppName: String? = nil,
        sourceURL: URL? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.zone = zone
        self.storage = storage
        self.kind = kind
        self.title = title
        self.searchText = searchText
        self.sourceApp = sourceApp
        self.sourceAppName = sourceAppName
        self.sourceURL = sourceURL
        self.isSensitive = false
        self.isPreviewOnly = false
        self.isStack = false
        self.isRenamed = false
        self.createdAt = createdAt
        self.lastUsedAt = createdAt
        self.useCount = 0
        self.syncVersion = 0
    }
}

// MARK: - 枚举

/// 区域：条目在哪里展示、保留多久（PRD-00 §8.1）。
public enum Zone: String, Codable, CaseIterable, Sendable {
    /// 剪贴板记录：按保留策略自动清理。
    case clipboard
    /// 暂存：临时，拖出后或闲置过期后自动清理。
    case shelf
    /// 库：持久，只有用户删除才会移除。
    case library
}

/// 存储方式：文件内容实际存放在哪里（PRD-02 §2.2）。没有原文件的内容固定为 `copy`。
public enum StorageMode: String, Codable, CaseIterable, Sendable {
    /// 只记住原文件的位置。
    case reference
    /// 库里有一份独立拷贝，原文件不动。
    case copy
    /// 文件移进库，原位置不再保留。
    case moved
}

/// 类型：由系统文件类型（UTI）或简单的格式规则决定，总是存在，不属于「分类」（PRD-00 §8.3）。
public enum ItemKind: String, Codable, CaseIterable, Sendable {
    case image, video, audio, pdf, document, spreadsheet, presentation, code, archive, installer, app, folder
    case text, richText, link, color, file
}

/// 分类的来源（PRD-03）。`jev` 是自动分类的结果，来自 Jev 或兼容 OpenAI Decisions API 的服务（D-32），
/// 实际应答的模型记在 `categoryModel` 中。
public enum CategorySource: String, Codable, Sendable {
    case jev, manual, agent
}

/// 引用健康状态（PRD-02 §10）。
public enum ReferenceHealth: String, Codable, Sendable {
    /// 原文件在原位置。
    case ok
    /// 原文件被移动或改名，书签已跟踪到新位置。
    case relocated
    /// 原文件所在的磁盘暂时不可用（如外接磁盘未连接）。
    case unavailable
    /// 原文件已被删除。
    case missing
}

// MARK: - 数据库

extension Item: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "item"

    public enum Columns {
        public static let rowID = Column(CodingKeys.rowID)
        public static let id = Column(CodingKeys.id)
        public static let zone = Column(CodingKeys.zone)
        public static let kind = Column(CodingKeys.kind)
        public static let title = Column(CodingKeys.title)
        public static let searchText = Column(CodingKeys.searchText)
        public static let parentRowID = Column(CodingKeys.parentRowID)
        public static let sourceApp = Column(CodingKeys.sourceApp)
        public static let sourceAppName = Column(CodingKeys.sourceAppName)
        public static let isSensitive = Column(CodingKeys.isSensitive)
        public static let sensitivityOverride = Column(CodingKeys.sensitivityOverride)
        public static let contentHash = Column(CodingKeys.contentHash)
        public static let createdAt = Column(CodingKeys.createdAt)
        public static let addedAt = Column(CodingKeys.addedAt)
        public static let lastUsedAt = Column(CodingKeys.lastUsedAt)
        public static let useCount = Column(CodingKeys.useCount)
        public static let expiresAt = Column(CodingKeys.expiresAt)
        public static let deletedAt = Column(CodingKeys.deletedAt)
        public static let extractedAt = Column(CodingKeys.extractedAt)
        public static let recognizedText = Column(CodingKeys.recognizedText)
        public static let recognizedAt = Column(CodingKeys.recognizedAt)
        public static let category = Column(CodingKeys.category)
        public static let categorySource = Column(CodingKeys.categorySource)
        public static let categoryConfidence = Column(CodingKeys.categoryConfidence)
        public static let categoryModel = Column(CodingKeys.categoryModel)
        public static let categorySuggestion = Column(CodingKeys.categorySuggestion)
        public static let classifiedAt = Column(CodingKeys.classifiedAt)
        public static let linkFetchedAt = Column(CodingKeys.linkFetchedAt)
        public static let isRenamed = Column(CodingKeys.isRenamed)
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        rowID = inserted.rowID
    }
}

extension Item {
    /// 来自 iPhone / iPad 通用剪贴板的内容，`sourceApp` 记为这个值，界面显示「其他设备」（CB-04）。
    public static let otherDeviceSource = "com.apple.is-remote-clipboard"

    /// Agent 来源用本机身份的摘要筛选，不在条目中保存可执行文件路径（PRD-05 §9）。
    public static let agentSourcePrefix = "agent."

    /// 文件类条目（SH-22）：引用的文件、内容库中的文件，或文件组成的堆。其他条目是剪贴板式的内容（文字、图片数据等）。
    public var isFile: Bool {
        storage != .copy || blobHash != nil || isStack
    }

    /// ST-26、CB-36：能在 wdrop 中修改内容：剪贴板和库中没有删除的文字、链接和颜色。暂存是临时中转，不改内容；
    /// 内容过大时只保存了开头，改了会丢掉后面的部分（CB-06）。
    public var isContentEditable: Bool {
        zone != .shelf && deletedAt == nil && !isFile && !isPreviewOnly
            && [.text, .richText, .link, .color].contains(kind)
    }

    /// 导出和拖出时的文件名（ST-25）：使用显示名。改过名、新名称又没有原文件的扩展名时补上，导出的文件仍能用原来的 App 打开。
    public var exportName: String {
        guard isRenamed, let path = originalPath ?? lastKnownPath else { return title }
        let original = URL(filePath: path).pathExtension
        guard !original.isEmpty, (title as NSString).pathExtension.lowercased() != original.lowercased() else {
            return title
        }
        return title + "." + original
    }
}

extension DerivableRequest<Item> {
    /// 某个区域中没有删除的顶层条目，最新的在前（CB-20、PRD-01 §3）。堆中的子条目不单独显示（ST-05）。
    public func visible(in zone: Zone) -> Self {
        filter(Item.Columns.zone == zone.rawValue && Item.Columns.deletedAt == nil && Item.Columns.parentRowID == nil)
            .order(Item.Columns.createdAt.desc, Item.Columns.rowID.desc)
    }

    /// 「最近删除」中的顶层条目，最近删除的在前（ST-23、MW-02）。只有库中删除的条目进入「最近删除」（D-12）。
    public func recentlyDeleted() -> Self {
        filter(
            Item.Columns.zone == Zone.library.rawValue && Item.Columns.deletedAt != nil
                && Item.Columns.parentRowID == nil
        )
        .order(Item.Columns.deletedAt.desc, Item.Columns.rowID.desc)
    }
}
