import Core
import Foundation
import GRDB

/// Sheet 中的搜索（SE-01、SE-04、SE-05），由 V-5 的验证代码整理而来；也负责筛选（SE-03）。
///
/// 3 个字以上的词用 trigram 全文索引，1–2 个字的词用子串匹配；多个词之间是「且」的关系。
/// 有全文索引能用的词时按相关度排序，越新的条目权重越高；只有短词或只有筛选时按时间倒序。
public struct ItemSearch: Sendable, Equatable {
    /// 在哪里搜索。
    public enum Scope: Sendable, Hashable {
        case zone(Zone)
        case zones(Set<Zone>)
        case recentlyDeleted
        /// 集合中的库条目（ST-24）。
        case collection(ItemCollection.ID)
    }

    /// MW-01：管理窗口的列表视图可以按名称、大小、时间、类型、分类排序。
    public struct Sort: Sendable, Hashable {
        public enum Field: Sendable, Hashable {
            /// 放进来的时间；「最近删除」中为删除的时间。
            case date
            case title, size, kind, category
            /// 来源 App 的名称。
            case source
        }

        public var field: Field
        public var ascending: Bool

        public init(_ field: Field, ascending: Bool) {
            self.field = field
            self.ascending = ascending
        }
    }

    public let scope: Scope
    public let filter: ItemFilter
    public let limit: Int
    /// nil 时有全文索引能用的词就按相关度排序，否则按时间倒序。
    public let sort: Sort?
    package var agentConstraints: AgentSearchConstraints?
    private let fullTextPattern: String?
    private let shortTerms: [String]
    /// SE-02：名称中含有某个搜索词的分类键。这个词出现在条目的文字中，或条目属于这些分类，都算匹配。
    private let categoryTerms: [String: [String]]
    /// SE-06：结果的卡片上高亮这些搜索词；没有搜索词（只有筛选）时为 nil。
    public let highlight: SearchHighlight?

    /// 只有空白字符时返回 nil，调用方直接显示全部条目。
    public init?(_ query: String, in scope: Scope, limit: Int) {
        let search = ItemSearch(query: query, in: scope, limit: limit)
        guard !search.isEmpty else { return nil }
        self = search
    }

    /// - Parameter categoryKeys: 名称中含有这个词的分类键（分类名由 App 按中英文提供）。
    public init(
        query: String, in scope: Scope, filter: ItemFilter = ItemFilter(), sort: Sort? = nil, limit: Int,
        categoryKeys: (String) -> [String] = { _ in [] }
    ) {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        self.scope = scope
        self.filter = filter
        self.sort = sort
        self.limit = limit
        var categoryTerms: [String: [String]] = [:]
        for term in terms {
            let keys = categoryKeys(term)
            if !keys.isEmpty { categoryTerms[term] = keys }
        }
        self.categoryTerms = categoryTerms
        highlight = SearchHighlight(terms: terms)
        // 和分类名匹配的词单独处理，不放进全文索引的查询
        let longTerms = terms.filter { $0.count >= 3 && categoryTerms[$0] == nil }
        fullTextPattern =
            longTerms.isEmpty ? nil : longTerms.map(Self.quoted).joined(separator: " AND ")
        shortTerms = terms.filter { $0.count < 3 && categoryTerms[$0] == nil }
    }

    /// 全文索引查询中的一个词：加引号，按字面匹配。
    private static func quoted(_ term: String) -> String {
        "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// 没有搜索词也没有筛选条件：调用方直接显示全部条目。
    public var isEmpty: Bool {
        fullTextPattern == nil && shortTerms.isEmpty && categoryTerms.isEmpty && filter.isEmpty
    }

    /// 和全文索引的列一致，包括图片中识别出的文字（SE-07）。
    private static let columns = ["item.title", "item.searchText", "item.sourceAppName", "item.recognizedText"]
    /// 1–2 个字的词在任意一列中出现即可。
    private static let substringCondition =
        "(" + columns.map { "\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ") + ")"

    private static func substringArguments(_ term: String) -> [any DatabaseValueConvertible] {
        let escaped = term.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return Array(repeating: "%\(escaped)%", count: columns.count)
    }
    /// SE-03：存储方式只用于文件类条目（与 `Item.isFile` 一致）；文字、网页图片等固定为副本，不算。
    private static let isFile = "(item.storage != 'copy' OR item.blobHash IS NOT NULL OR item.isStack = 1)"

    public func fetch(_ db: Database) throws -> [Item] {
        try Item.fetchAll(db, sql: sql(selecting: "item.*"), arguments: arguments)
    }

    /// MW-01、CB-35：管理窗口中的行，全文只取开头一段（见 `ItemRow`）。
    public func fetchRows(_ db: Database) throws -> [ItemRow] {
        try fetchRows(db, size: ItemRow.displaySize)
    }

    fileprivate func fetchRows(_ db: Database, size: String) throws -> [ItemRow] {
        try Row.fetchAll(db, sql: sql(selecting: ItemRow.selection(in: db, size: size)), arguments: arguments)
            .map(ItemRow.init)
    }

    /// 不限条数时一共有多少个结果。
    public func count(_ db: Database) throws -> Int {
        let (from, conditions, arguments) = query(excluding: [])
        return try Int.fetchOne(
            db, sql: "SELECT COUNT(*) \(from) WHERE \(conditions.joined(separator: " AND "))",
            arguments: StatementArguments(arguments)) ?? 0
    }

    private var arguments: StatementArguments {
        StatementArguments(query(excluding: []).arguments)
    }

    private func sql(selecting columns: String) -> String {
        let (from, conditions, _) = query(excluding: [])
        let offset = agentConstraints?.offset ?? 0
        return """
            SELECT \(columns) \(from) WHERE \(conditions.joined(separator: " AND "))
            ORDER BY \(order) LIMIT \(limit) OFFSET \(offset)
            """
    }

    private var order: String {
        let isDeleted = scope == .recentlyDeleted
        guard let sort else {
            if fullTextPattern != nil {
                // bm25 越小越相关（负数）；除以随时间增大的系数，30 天前的条目权重减半（SE-04）
                let tieBreak = agentConstraints == nil ? "" : ", item.createdAt DESC, item.rowID DESC"
                return """
                    bm25(item_fts, 5.0, 1.0, 1.0)
                        / (1.0 + (julianday('now') - julianday(item.createdAt)) / 30.0)\(tieBreak)
                    """
            }
            return "item.createdAt DESC, item.rowID DESC"
        }
        let direction = sort.ascending ? "ASC" : "DESC"
        // 值相同时按时间倒序，结果稳定
        let tiebreak = "item.createdAt DESC, item.rowID DESC"
        switch sort.field {
        case .date:
            let column = isDeleted ? "item.deletedAt" : "item.createdAt"
            return "\(column) \(direction), item.rowID \(direction)"
        case .title: return "item.title COLLATE NOCASE \(direction), \(tiebreak)"
        case .size: return "\(ItemRow.displaySize) \(direction), \(tiebreak)"
        // 类型按 `ItemKind` 的顺序：同类的文件排在一起
        case .kind:
            let cases = ItemKind.allCases.enumerated().map { "WHEN '\($1.rawValue)' THEN \($0)" }
            return "CASE item.kind \(cases.joined(separator: " ")) END \(direction), \(tiebreak)"
        // 没有分类的排在最后
        case .category: return "item.category IS NULL, item.category \(direction), \(tiebreak)"
        case .source:
            return "item.sourceAppName IS NULL, item.sourceAppName COLLATE NOCASE \(direction), \(tiebreak)"
        }
    }

    /// SE-03：每个筛选菜单中的选项和数量。某一项的数量按其他筛选条件统计，不受它自己的选择影响：
    /// 选了「图片」之后，「类型」菜单仍然列出其他类型，可以直接换一个。
    ///
    /// 按存储方式、来源和实际存在的类型/分类组合分组，再汇总；一个堆在每个选项中只算一次。
    public func facets(_ db: Database) throws -> ItemFacets {
        let (from, conditions, arguments) = query(excluding: [.kind, .storage, .sourceApp, .category])
        let groups = try Row.fetchAll(
            db,
            sql: """
                SELECT COALESCE(childValues.members, json_array(json_object('kind', item.kind, 'category', item.category))) AS members,
                    item.storage AS storage, \(Self.isFile) AS isFile,
                    item.sourceApp AS sourceApp, MAX(item.sourceAppName) AS name,
                    COUNT(*) AS count
                \(from)
                LEFT JOIN (
                    SELECT parentRowID, deletedAt IS NULL AS active,
                        json_group_array(DISTINCT json_object('kind', kind, 'category', category)) AS members
                    FROM item WHERE parentRowID IS NOT NULL GROUP BY parentRowID, active
                ) childValues ON childValues.parentRowID = item.rowID AND childValues.active = (item.deletedAt IS NULL)
                WHERE \(conditions.joined(separator: " AND "))
                GROUP BY COALESCE(childValues.members, json_array(json_object('kind', item.kind, 'category', item.category))),
                    item.storage, isFile, item.sourceApp
                """,
            arguments: StatementArguments(arguments)
        ).map(Group.init)

        func total<Key: Hashable>(
            excluding dimension: ItemFilter.Dimension, by keys: (Group, [Member]) -> [Key]
        ) -> [(key: Key, count: Int)] {
            var counts: [Key: Int] = [:]
            for group in groups where group.matches(filter, excluding: dimension) {
                let members = group.members.filter { $0.matches(filter, excluding: dimension) }
                guard !members.isEmpty else { continue }
                for value in Set(keys(group, members)) { counts[value, default: 0] += group.count }
            }
            return counts.map { ($0.key, $0.value) }
        }
        func sorted<Value>(_ options: [ItemFacets.Option<Value>], by name: (Value) -> String) -> [ItemFacets.Option<
            Value
        >] {
            options.sorted { ($0.count, name($1.value)) > ($1.count, name($0.value)) }
        }

        var facets = ItemFacets()
        facets.kinds = sorted(
            total(excluding: .kind) { _, members in members.map(\.kind) }.map { .init(value: $0.key, count: $0.count) }
        ) {
            $0.rawValue
        }
        facets.storages = sorted(
            total(excluding: .storage) { group, _ in group.isFile ? [group.storage].compactMap { $0 } : [] }
                .map { .init(value: $0.key, count: $0.count) }
        ) { $0.rawValue }
        facets.categories = sorted(
            total(excluding: .category) { _, members in members.compactMap(\.category) }.map {
                .init(value: $0.key, count: $0.count)
            }
        ) { $0 }
        let names = Dictionary(groups.compactMap { group in group.sourceApp.map { ($0, group.name) } }) { $0 ?? $1 }
        facets.sourceApps = total(excluding: .sourceApp) { group, _ in [group.sourceApp].compactMap { $0 } }
            .sorted { ($0.count, $1.key) > ($1.count, $0.key) }
            .map { ItemFacets.SourceApp(bundleID: $0.key, name: names[$0.key] ?? nil, count: $0.count) }
        return facets
    }

    /// 分组统计的一行：四项筛选的取值都相同的条目数。
    private struct Group {
        let members: [Member]
        let storage: StorageMode?
        let isFile: Bool
        let sourceApp: String?
        let name: String?
        let count: Int

        init(_ row: Row) throws {
            members = try JSONDecoder().decode([Member].self, from: Data((row["members"] as String).utf8))
            storage = (row["storage"] as String?).flatMap(StorageMode.init)
            isFile = row["isFile"]
            sourceApp = row["sourceApp"]
            name = row["name"]
            count = row["count"]
        }

        func matches(_ filter: ItemFilter, excluding dimension: ItemFilter.Dimension) -> Bool {
            (dimension == .storage || filter.storage.map { isFile && $0 == storage } ?? true)
                && (dimension == .sourceApp || filter.sourceApp.map { $0 == sourceApp } ?? true)
        }
    }

    /// SE-03：组合筛选必须由同一个子文件满足，不能用文档的分类去匹配另一个代码文件的类型。
    private struct Member: Decodable {
        let kind: ItemKind
        let category: String?

        func matches(_ filter: ItemFilter, excluding dimension: ItemFilter.Dimension) -> Bool {
            (dimension == .kind || filter.kind.map { $0 == kind } ?? true)
                && (dimension == .category || filter.category.map { $0 == category } ?? true)
        }
    }

    /// 搜索和筛选的条件。`excluding` 中的几项筛选不参与（统计选项时由 `facets` 自己处理）。
    private func query(
        excluding excluded: Set<ItemFilter.Dimension>
    ) -> (from: String, conditions: [String], arguments: [any DatabaseValueConvertible]) {
        var conditions: [String] = []
        var arguments: [any DatabaseValueConvertible] = []
        switch scope {
        case .zone(let zone):
            conditions.append("item.zone = ? AND item.deletedAt IS NULL")
            arguments.append(zone.rawValue)
        case .zones(let zones):
            // Agent visibility already applies the same zones and excludes deleted items.
            guard agentConstraints?.visibility.zones != zones else { break }
            if zones.isEmpty {
                conditions.append("0")
            } else {
                let placeholders = databaseQuestionMarks(count: zones.count)
                conditions.append("item.zone IN (\(placeholders)) AND item.deletedAt IS NULL")
                arguments += zones.map(\.rawValue).sorted()
            }
        case .recentlyDeleted:
            // 只有库中删除的条目进入「最近删除」（D-12）
            conditions.append("item.zone = ? AND item.deletedAt IS NOT NULL")
            arguments.append(Zone.library.rawValue)
        case .collection(let id):
            // ST-24：集合中只显示库中没有删除的条目
            conditions.append(
                "item.zone = ? AND item.deletedAt IS NULL AND item.rowID IN (\(AppDatabase.collectionMemberRowIDs))")
            arguments += [Zone.library.rawValue, id]
        }
        // 堆中的子条目不单独显示（ST-05）
        conditions.append("item.parentRowID IS NULL")
        if let agentConstraints {
            let visibility = agentConstraints.visibility.condition()
            conditions.append(visibility.sql)
            arguments += visibility.arguments
            if let source = agentConstraints.sourceApp {
                conditions.append("(item.sourceApp = ? COLLATE NOCASE OR item.sourceAppName = ? COLLATE NOCASE)")
                arguments += [source, source]
            }
            if let until = agentConstraints.until {
                conditions.append("item.createdAt <= ?")
                arguments.append(until)
            }
            if let before = agentConstraints.before {
                conditions.append("(item.createdAt < ? OR (item.createdAt = ? AND item.rowID < ?))")
                arguments += [before.date, before.date, before.rowID]
            }
        }

        // 短词：在任意一列中出现即可。LIKE 对英文不区分大小写
        for term in shortTerms {
            conditions.append(Self.substringCondition)
            arguments += Self.substringArguments(term)
        }
        // SE-02：和分类名匹配的词，出现在文字中或条目属于这些分类都算
        for (term, keys) in categoryTerms.sorted(by: { $0.key < $1.key }) {
            let placeholders = databaseQuestionMarks(count: keys.count)
            let categoryMatch = """
                (item.category IN (\(placeholders)) OR EXISTS (
                    SELECT 1 FROM item child WHERE child.parentRowID = item.rowID
                        AND (child.deletedAt IS NULL) = (item.deletedAt IS NULL)
                        AND child.category IN (\(placeholders))
                ))
                """
            if term.count >= 3 {
                conditions.append(
                    "(item.rowID IN (SELECT rowid FROM item_fts WHERE item_fts MATCH ?) OR \(categoryMatch))"
                )
                arguments.append(Self.quoted(term))
            } else {
                conditions.append("(\(Self.substringCondition) OR \(categoryMatch))")
                arguments += Self.substringArguments(term)
            }
            arguments += keys
            arguments += keys
        }

        // SE-03 的筛选
        var memberConditions: [String] = []
        var memberArguments: [any DatabaseValueConvertible] = []
        if !excluded.contains(.kind), let kind = filter.kind {
            memberConditions.append("kind = ?")
            memberArguments.append(kind.rawValue)
        }
        if !excluded.contains(.category), let category = filter.category {
            memberConditions.append("category = ?")
            memberArguments.append(category)
        } else if let keys = agentConstraints?.categoryKeys, !keys.isEmpty {
            memberConditions.append("category IN (\(databaseQuestionMarks(count: keys.count)))")
            memberArguments += keys
        }
        if !memberConditions.isEmpty {
            let itemMatch = memberConditions.map { "item.\($0)" }.joined(separator: " AND ")
            let childMatch = memberConditions.map { "child.\($0)" }.joined(separator: " AND ")
            // ST-05、SE-03：按同一个子文件的实际类型和分类匹配，结果仍只显示整个堆。
            conditions.append(
                """
                ((item.isStack = 0 AND \(itemMatch)) OR EXISTS (
                    SELECT 1 FROM item child
                    WHERE child.parentRowID = item.rowID AND \(childMatch)
                        AND (child.deletedAt IS NULL) = (item.deletedAt IS NULL)
                ))
                """)
            arguments += memberArguments
            arguments += memberArguments
        }
        if !excluded.contains(.storage), let storage = filter.storage {
            conditions.append("item.storage = ? AND \(Self.isFile)")
            arguments.append(storage.rawValue)
        }
        if !excluded.contains(.sourceApp), let sourceApp = filter.sourceApp {
            conditions.append("item.sourceApp = ?")
            arguments.append(sourceApp)
        }
        if let since = filter.since {
            conditions.append("item.createdAt >= ?")
            arguments.append(since)
        }

        guard let fullTextPattern else { return ("FROM item", conditions, arguments) }
        conditions.insert("item_fts MATCH ?", at: 0)
        arguments.insert(fullTextPattern, at: 0)
        return ("FROM item_fts JOIN item ON item.rowID = item_fts.rowid", conditions, arguments)
    }
}

extension AppDatabase {
    /// 搜索结果；数据库变化时重新搜索（SE-01）。
    public func observe(_ search: ItemSearch) -> some AsyncSequence<[Item], any Error> {
        ValueObservation.tracking { db in
            try search.fetch(db)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// 筛选菜单的选项和数量（SE-03）；数据库变化时重新统计。
    public func observeFacets(_ search: ItemSearch) -> some AsyncSequence<ItemFacets, any Error> {
        ValueObservation.tracking { db in
            try search.facets(db)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    public func facets(of search: ItemSearch) throws -> ItemFacets {
        try writer.read { db in
            try search.facets(db)
        }
    }

    public func items(matching search: ItemSearch) throws -> [Item] {
        try writer.read { db in
            try search.fetch(db)
        }
    }

    /// SH-20：底部栏只观察卡片所需的文本开头和字数，不统计全部结果或查询列表用的格式大小。
    public func observeCardRows(_ search: ItemSearch) -> some AsyncSequence<[ItemRow], any Error> {
        ValueObservation.tracking { db in
            try search.fetchRows(db, size: "0")
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// MW-01、CB-35：管理窗口中的行和结果的总数；数据库变化时重新读取。
    public func observeRows(_ search: ItemSearch) -> some AsyncSequence<ItemRows, any Error> {
        ValueObservation.tracking { db in
            ItemRows(rows: try search.fetchRows(db), totalCount: try search.count(db))
        }
        .removeDuplicates()
        .values(in: writer)
    }
}

/// 管理窗口中显示的行（最多 `limit` 行）和不限条数时的结果总数。
public struct ItemRows: Equatable, Sendable {
    public var rows: [ItemRow]
    public var totalCount: Int

    public init(rows: [ItemRow] = [], totalCount: Int = 0) {
        self.rows = rows
        self.totalCount = totalCount
    }
}
