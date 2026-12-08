import Core
import Foundation

/// JV-10：本地估算，不读取文件、不调用服务；只保留预览过的 ID，确认时重新检查资格。
public struct ClassificationPlan: Sendable {
    public let ids: [Item.ID]
    public let estimatedTokens: Int
    public var count: Int { ids.count }

    public init(
        database: AppDatabase, zones: Set<Zone>, ignoredApps: Set<String>, reclassify: Bool = false,
        excerptLength: Int, categories: [CategoryDefinition] = Categories.automatic
    ) throws {
        var ids: [Item.ID] = []
        var estimatedTokens = 0
        let overhead = Self.overhead(categories: categories)
        try database.forEachClassificationPreview(
            zones: zones, ignoredApps: ignoredApps, reclassify: reclassify, excerptLength: excerptLength
        ) { item in
            ids.append(item.id)
            estimatedTokens += Self.estimate(item, excerptLength: excerptLength, overhead: overhead)
        }
        self.ids = ids
        self.estimatedTokens = estimatedTokens
    }

    /// 供已有内存样本的估算对照使用；数据库预览必须走上面的逐条读取入口。
    init(items: [Item], excerptLength: Int, categories: [CategoryDefinition] = Categories.automatic) {
        ids = items.map(\.id)
        let overhead = Self.overhead(categories: categories)
        estimatedTokens = items.reduce(0) { $0 + Self.estimate($1, excerptLength: excerptLength, overhead: overhead) }
    }

    private static func overhead(categories: [CategoryDefinition]) -> Int {
        // 包含固定问题和类目描述。ASCII 按约 4 字符/token，其他字符按约 1 token；不是计费数。
        Self.tokens(DecisionClient.instructions)
            + categories.reduce(100) { $0 + Self.tokens($1.key + $1.description) + 8 }
    }

    private static func estimate(_ item: Item, excerptLength: Int, overhead: Int) -> Int {
        let length = max(0, min(excerptLength, 4_000))
        let state = ClassificationState(item: item, excerptLength: length)
        let encoded = (try? JSONEncoder().encode(state)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        // 尚未完成提取的文件按允许的摘录上限预留，不能为了估算触发文件读取或占位文件下载。
        let unextracted = item.isFile && item.extractedAt == nil ? length : 0
        return overhead + Self.tokens(encoded) + unextracted
    }

    private static func tokens(_ text: String) -> Int {
        var ascii = 0
        var other = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII { ascii += 1 } else { other += 1 }
        }
        return (ascii + 3) / 4 + other
    }
}
