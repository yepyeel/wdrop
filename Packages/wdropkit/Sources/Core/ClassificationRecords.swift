import Foundation
import GRDB

/// JV-21：确认重新分类只需 ID 和手动分类状态，不把正文或文件书签带回界面。
public struct ClassificationCandidate: Codable, FetchableRecord, Sendable {
    public let id: Item.ID
    public let categorySource: CategorySource?
}

/// 自动分类的队列和结果（PRD-03 §5）。队列由查询得出，保存在数据库中，App 重启后继续。
extension AppDatabase {
    /// 等待分类的条目（PRD-03 §5.1）：
    /// - 打开智能分类、并且所在区域开启分类范围之后放进来的、没有删除的条目；用户手动设置过分类的不再自动分类；
    /// - 堆本身不分类，其中的每个文件单独分类；
    /// - 剪贴板中的敏感内容、少于 8 个字符的文字不分类；
    /// - 图片暂不分类（D-33）；
    /// - 被忽略 App 中的条目（如从它拖进来的内容）永远不发送（PRD-03 §8）；
    /// - 文件等正文摘录提取完再分类（SE-02），否则只能发送文件名。
    private static func eligibleForClassification(zones: Set<Zone>, ignoredApps: Set<String>) -> QueryInterfaceRequest<
        Item
    > {
        Item.filter(
            sql: """
                deletedAt IS NULL AND isStack = 0 AND isSensitive = 0 AND kind != 'image'
                AND NOT (zone = 'clipboard' AND kind IN ('text', 'richText') AND length(trim(searchText)) < 8)
                """
        )
        .filter(zones.map(\.rawValue).contains(Item.Columns.zone))
        .filter(Item.Columns.sourceApp == nil || !ignoredApps.contains(Item.Columns.sourceApp))
    }

    /// `zoneSince` 是各区域最近一次开启分类范围的时间（JV-09）：区域关闭期间放进来的条目，
    /// 和总开关打开前的一样，只能经补分类确认后发送（JV-10）。
    private static func needsClassification(
        since: Date, ignoredApps: Set<String>, zones: Set<Zone>, zoneSince: [Zone: Date]
    ) -> QueryInterfaceRequest<Item> {
        // 粘贴后移到最前（CB-24）会改 createdAt，判断时用放进来的时间
        let addedAt = Item.Columns.addedAt ?? Item.Columns.createdAt
        let isNew = zones.map { zone in
            Item.Columns.zone == zone.rawValue && addedAt >= max(since, zoneSince[zone] ?? since)
        }
        .joined(operator: .or)
        return eligibleForClassification(zones: zones, ignoredApps: ignoredApps)
            .filter(
                Column("classificationRequest") != nil
                    || (Item.Columns.classifiedAt == nil && Item.Columns.categorySource == nil && isNew)
            )
            .filter(sql: "extractedAt IS NOT NULL OR (blobHash IS NULL AND bookmark IS NULL)")
    }

    /// JV-10、JV-22：预览与入队共用过滤规则。补分类不重做已经处理过的条目；批量重分类保留手动分类。
    public func classificationCandidates(
        zones: Set<Zone>, ignoredApps: Set<String>, reclassify: Bool = false, ids: [Item.ID]? = nil,
        includeManual: Bool = false
    ) throws -> [ClassificationCandidate] {
        try writer.read { db in
            // 管理窗口可以持续加载后全选；分批绑定 ID，避免超过 SQLite 参数上限。
            let groups: [[Item.ID]?]
            if let ids {
                groups = stride(from: 0, to: ids.count, by: 400).map { Array(ids[$0..<min($0 + 400, ids.count)]) }
            } else {
                groups = [nil]
            }
            var candidates: [ClassificationCandidate] = []
            var seen: Set<Item.ID> = []
            for group in groups {
                let cursor = try Self.classificationCandidatesRequest(
                    zones: zones, ignoredApps: ignoredApps,
                    reclassify: reclassify, ids: group, includeManual: includeManual
                )
                .select(Item.Columns.id, Item.Columns.categorySource)
                .asRequest(of: ClassificationCandidate.self)
                .fetchCursor(db)
                while let candidate = try cursor.next() {
                    // 堆和成员可能同时入选，也可能跨批次入选；确认数量不重复计算。
                    if seen.insert(candidate.id).inserted { candidates.append(candidate) }
                }
            }
            return candidates
        }
    }

    /// JV-10：在同一个读取快照中逐条估算，不能先 fetchAll 再截短大量历史正文。
    /// 仅用于预览；SQL 按 Unicode 标量截短正文，文件保留第一行路径供 Item.excerpt 剥离。
    /// 回调只应累计 ID 和估算值，不保留 Item，也不在读取事务内执行写入。
    public func forEachClassificationPreview(
        zones: Set<Zone>, ignoredApps: Set<String>, reclassify: Bool = false, excerptLength: Int,
        _ visit: (Item) throws -> Void
    ) throws {
        let length = max(0, min(excerptLength, 4_000))
        try writer.read { db in
            let cursor = try Self.classificationCandidatesRequest(
                zones: zones, ignoredApps: ignoredApps, reclassify: reclassify, ids: nil, includeManual: false
            )
            .select(
                AllColumnsExcluding(["searchText", "bookmark"]),
                // 估算不使用书签；isFile 由 storage / blobHash 判断，不因省略书签而改变。
                SQL(sql: "NULL").sqlExpression.forKey("bookmark"),
                SQL(
                    sql: """
                        CASE WHEN storage = 'copy' AND blobHash IS NULL
                            THEN substr(searchText, 1, ?)
                        WHEN instr(ltrim(searchText, char(10)), char(10)) > 0
                            THEN substr(ltrim(searchText, char(10)), 1,
                                instr(ltrim(searchText, char(10)), char(10)) + ?)
                        ELSE '' END
                        """, arguments: [length, length]
                ).sqlExpression.forKey("searchText")
            )
            .fetchCursor(db)
            while let item = try cursor.next() { try visit(item) }
        }
    }

    private static func classificationCandidatesRequest(
        zones: Set<Zone>, ignoredApps: Set<String>, reclassify: Bool, ids: [Item.ID]?, includeManual: Bool
    ) -> QueryInterfaceRequest<Item> {
        var request = eligibleForClassification(zones: zones, ignoredApps: ignoredApps)
        if let ids {
            request = request.filter(withChildren(of: ids).select(Item.Columns.rowID).contains(Item.Columns.rowID))
        }
        if !includeManual {
            request = request.filter(
                Item.Columns.categorySource == nil || Item.Columns.categorySource != CategorySource.manual.rawValue)
        }
        if !reclassify {
            request = request.filter(Item.Columns.classifiedAt == nil && Item.Columns.categorySource == nil)
                .filter(Column("classificationRequest") == nil)
        }
        return request
    }

    /// 保留原分类，只有新结果成功写入才替换；请求在重启后仍存在。
    /// `isCurrent` 在写入事务中调用（D-46）：返回 false 时说明用户在确认之后关闭了开关或分类范围，放弃入队。
    /// 撤回请求的写入与这里串行执行，所以要么撤回在入队之后，要么这里已经看到关闭。
    @discardableResult
    public func enqueueClassification(
        zones: Set<Zone>, ignoredApps: Set<String>, reclassify: Bool = false, ids: [Item.ID]? = nil,
        includeManual: Bool = false, isCurrent: @Sendable () -> Bool = { true }
    ) throws -> Int {
        try writer.write { db in
            guard isCurrent() else { return 0 }
            // 大批量补分类保持单个事务，但分批绑定 ID，避免 SQLite 变量数上限。
            let groups: [[Item.ID]?]
            if let ids {
                groups = stride(from: 0, to: ids.count, by: 400).map { Array(ids[$0..<min($0 + 400, ids.count)]) }
            } else {
                groups = [nil]
            }
            let token = UUID().uuidString
            var count = 0
            for group in groups {
                count += try Self.classificationCandidatesRequest(
                    zones: zones, ignoredApps: ignoredApps,
                    reclassify: reclassify, ids: group, includeManual: includeManual
                )
                .updateAll(
                    db, Column("classificationRequest").set(to: token),
                    Column("classificationForcesRequest").set(to: reclassify))
            }
            return count
        }
    }

    /// JV-08、JV-09：关闭总开关或分类范围时撤回还没处理的补分类和重新分类，再次开启后不会不经确认继续发送。
    /// 已有分类保留；没有分类过的条目之后仍可补分类。返回撤回的条目数。
    @discardableResult
    public func cancelClassificationRequests(in zones: Set<Zone> = Set(Zone.allCases)) throws -> Int {
        try writer.write { db in try Self.cancelClassificationRequests(in: zones, db) }
    }

    private static func cancelClassificationRequests(in zones: Set<Zone>, _ db: Database) throws -> Int {
        try Item.filter(Column("classificationRequest") != nil)
            .filter(zones.map(\.rawValue).contains(Item.Columns.zone))
            .updateAll(
                db, Column("classificationRequest").set(to: nil), Column("classificationForcesRequest").set(to: false))
    }

    /// 每次发送（包括重试）前重新核对隐私、区域和请求版本。
    public func classificationItem(
        matching snapshot: Item, since: Date, zones: Set<Zone>, zoneSince: [Zone: Date] = [:],
        ignoredApps: Set<String>
    ) throws -> Item? {
        try writer.read { db in
            let current = try Self.needsClassification(
                since: since, ignoredApps: ignoredApps, zones: zones, zoneSince: zoneSince
            )
            .filter(Item.Columns.id == snapshot.id).fetchOne(db)
            guard current?.classificationRequest == snapshot.classificationRequest else { return nil }
            return current
        }
    }

    /// 最新的在前：刚放进来的条目先有分类。`ignoredApps` 是剪贴板设置中忽略的 App（CB-11）。
    public func itemsNeedingClassification(
        since: Date, ignoredApps: Set<String> = [], zones: Set<Zone> = Set(Zone.allCases),
        zoneSince: [Zone: Date] = [:], limit: Int
    ) throws -> [Item] {
        try writer.read { db in
            try Self.needsClassification(since: since, ignoredApps: ignoredApps, zones: zones, zoneSince: zoneSince)
                .order(Item.Columns.createdAt.desc, Item.Columns.rowID.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// 等待分类的条目数；数据库变化时给出新的值。
    public func observeClassificationBacklog(
        since: Date, ignoredApps: Set<String> = [], zones: Set<Zone> = Set(Zone.allCases),
        zoneSince: [Zone: Date] = [:]
    ) -> AsyncValueObservation<Int> {
        ValueObservation.trackingConstantRegion { db in
            try Self.needsClassification(since: since, ignoredApps: ignoredApps, zones: zones, zoneSince: zoneSince)
                .fetchCount(db)
        }
        .removeDuplicates()
        .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    /// PRD-03 §5.1：内容相同（指纹一致）的条目已有自动分类时，直接复用结果。
    public func existingClassification(for item: Item) throws -> Item? {
        let hashes = [item.contentHash, item.blobHash].compactMap { $0 }
        guard !hashes.isEmpty else { return nil }
        return try writer.read { db in
            try Item.filter(Item.Columns.id != item.id && Item.Columns.categorySource == CategorySource.jev.rawValue)
                .filter(hashes.contains(Column("contentHash")) || hashes.contains(Column("blobHash")))
                .order(Item.Columns.classifiedAt.desc)
                .fetchOne(db)
        }
    }

    /// 写入自动分类的结果（PRD-03 §5.4）。`category` 为 nil 时只记下处理过（置信度太低或请求失败）。
    /// 只改分类相关的几列；用户在这期间手动设置了分类时不覆盖（JV-20）。
    public func saveClassification(
        category: String?, confidence: Double?, model: String?, suggestion: String?, for id: Item.ID,
        at date: Date = .now, request: String? = nil,
        zones: Set<Zone> = Set(Zone.allCases), ignoredApps: Set<String> = []
    ) throws {
        try writer.write { db in
            var target = Self.eligibleForClassification(zones: zones, ignoredApps: ignoredApps).filter(
                Item.Columns.id == id
            )
            .filter(Column("classificationRequest") == request)
            if request == nil {
                target = target.filter(Item.Columns.categorySource == nil && Item.Columns.classifiedAt == nil)
            }
            // D-47：重新分类没有得到可用的结果（请求失败，或置信度低于阈值、按 PRD-03 §5.4 不写入分类）时
            // 保留原分类，包括确认替换的手动分类，只消费这次请求，避免无休止重试。没有原分类的条目照常记下置信度和建议。
            if request != nil, category == nil {
                var kept = target
                if confidence != nil {
                    kept = kept.filter(
                        Item.Columns.category != nil || Item.Columns.categorySource == CategorySource.manual.rawValue)
                }
                let count = try kept.updateAll(
                    db, Column("classificationRequest").set(to: nil),
                    Column("classificationForcesRequest").set(to: false), Item.Columns.classifiedAt.set(to: date))
                if count > 0 || confidence == nil { return }
            }
            _ = try target.updateAll(
                db,
                Item.Columns.category.set(to: category),
                Item.Columns.categorySource.set(to: category == nil ? nil : CategorySource.jev.rawValue),
                Item.Columns.categoryConfidence.set(to: confidence),
                Item.Columns.categoryModel.set(to: model),
                Item.Columns.categorySuggestion.set(to: suggestion),
                Item.Columns.classifiedAt.set(to: date),
                Column("classificationRequest").set(to: nil), Column("classificationForcesRequest").set(to: false))
        }
    }

    /// JV-20：手动设置分类，之后不会被自动结果覆盖。`category` 为 nil 表示「没有分类」，同样不再自动分类。
    /// 堆的分类同时设到其中的文件上。
    public func setCategory(_ category: String?, for ids: [Item.ID], at date: Date = .now) throws {
        try writer.write { db in try Self.setCategory(category, source: .manual, for: ids, at: date, in: db) }
    }

    package static func setAgentCategory(_ category: String, for id: Item.ID, in db: Database) throws {
        try setCategory(category, source: .agent, for: [id], at: .now, in: db)
    }

    private static func setCategory(
        _ category: String?, source: CategorySource, for ids: [Item.ID], at date: Date, in db: Database
    ) throws {
        var target = Self.withChildren(of: ids)
        if source == .agent {
            target = target.filter(
                Item.Columns.categorySource == nil || Item.Columns.categorySource != CategorySource.manual.rawValue)
        }
        _ = try target.updateAll(
            db,
            Item.Columns.category.set(to: category),
            Item.Columns.categorySource.set(to: source.rawValue),
            Item.Columns.categoryConfidence.set(to: nil),
            Item.Columns.categoryModel.set(to: nil),
            Item.Columns.categorySuggestion.set(to: nil),
            Item.Columns.classifiedAt.set(to: date),
            Column("classificationRequest").set(to: nil), Column("classificationForcesRequest").set(to: false))
    }

    /// JV-13：落在「其他」或未分类的条目，是 AI 整理类目的素材。发送规则和自动分类相同（敏感内容、图片、
    /// 被忽略 App 中的条目不发送）；只取分类服务判断过的，手动设置过分类的不动。最新的在前。
    public func categorySuggestionItems(zones: Set<Zone>, ignoredApps: Set<String>, limit: Int) throws -> [Item] {
        try writer.read { db in
            try Self.eligibleForClassification(zones: zones, ignoredApps: ignoredApps)
                .filter(Item.Columns.classifiedAt != nil)
                .filter(
                    Item.Columns.categorySource == nil
                        || Item.Columns.categorySource != CategorySource.manual.rawValue
                )
                .filter(Item.Columns.category == nil || Item.Columns.category == "other")
                .order(Item.Columns.createdAt.desc, Item.Columns.rowID.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// JV-13：已经自动分到具体类目的条目，用来检查候选和现有类目是否重叠。不用手动分类的条目：它们没有发送过。
    public func automaticallyCategorizedItems(
        zones: Set<Zone>, ignoredApps: Set<String>, limit: Int
    ) throws -> [Item] {
        try writer.read { db in
            try Self.eligibleForClassification(zones: zones, ignoredApps: ignoredApps)
                .filter(Item.Columns.categorySource == CategorySource.jev.rawValue)
                .filter(Item.Columns.category != nil && Item.Columns.category != "other")
                .order(Item.Columns.createdAt.desc, Item.Columns.rowID.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// D-84：删除自定义类目时，清除条目上的这个分类，手动设置的也一样，否则卡片上只剩一个没有名字的键。
    /// 记下处理过：这些条目不会因此被自动发送。
    @discardableResult
    public func removeCategory(_ key: String, at date: Date = .now) throws -> Int {
        try writer.write { db in
            try Item.filter(Item.Columns.category == key)
                .updateAll(
                    db,
                    Item.Columns.category.set(to: nil),
                    Item.Columns.categorySource.set(to: nil),
                    Item.Columns.categoryConfidence.set(to: nil),
                    Item.Columns.categoryModel.set(to: nil),
                    Item.Columns.classifiedAt.set(to: date))
        }
    }

    /// 分到这个类目的条目数，删除类目前告诉用户。
    public func itemCount(inCategory key: String) throws -> Int {
        try writer.read { db in
            try Item.filter(Item.Columns.category == key && Item.Columns.deletedAt == nil).fetchCount(db)
        }
    }

    /// JV-08：清除所有自动分类，手动设置的保留。清除后不会自动重新分类。返回清除的条目数。
    @discardableResult
    public func clearAutomaticCategories() throws -> Int {
        try writer.write { db in
            // 清除后不会自动重新分类：一并撤回还没处理的补分类和重新分类，包括还没有分类的条目。
            _ = try Self.cancelClassificationRequests(in: Set(Zone.allCases), db)
            return try Item.filter(Item.Columns.categorySource == CategorySource.jev.rawValue)
                .updateAll(
                    db,
                    Item.Columns.category.set(to: nil),
                    Item.Columns.categorySource.set(to: nil),
                    Item.Columns.categoryConfidence.set(to: nil),
                    Item.Columns.categoryModel.set(to: nil),
                    Item.Columns.categorySuggestion.set(to: nil))
        }
    }

    /// 带自动分类的条目数，用于「清除所有自动分类」的确认。
    public func automaticCategoryCount() throws -> Int {
        try writer.read { db in
            try Item.filter(Item.Columns.categorySource == CategorySource.jev.rawValue).fetchCount(db)
        }
    }
}
