import Foundation
import GRDB

/// 集合的颜色（ST-24、D-87）：库中卡片头部的色块。这里只保存名称，具体的色值由界面决定。
public enum CollectionColor: String, Codable, CaseIterable, Sendable {
    case red, orange, amber, green, teal, blue, indigo, purple, pink, gray

    /// 新集合自动取色的先后：相邻的颜色差别大，灰色和没有集合的卡片接近，排在最后。
    static let automaticOrder: [CollectionColor] = [
        .blue, .orange, .green, .purple, .pink, .teal, .red, .amber, .indigo, .gray,
    ]
}

/// 集合（ST-24）：库中条目的分组。一个条目可以属于多个集合；删除集合不删除条目。
///
/// 只有库中的条目显示在集合里：条目离开库（如撤销钉住）后不再显示，回到库后重新出现。
public struct ItemCollection: Codable, Equatable, Identifiable, Sendable {
    /// 表内的整数主键，成员表引用它，插入前为 nil。
    public internal(set) var rowID: Int64?
    public var id: UUID
    public var name: String
    /// D-87：库中卡片头部的色块。
    public var color: CollectionColor
    public var createdAt: Date
    /// 最近一次有条目加入的时间：投放态中最近用过的集合排在前面（SH-44）。
    public var lastUsedAt: Date

    public init(id: UUID = UUID(), name: String, color: CollectionColor = .blue, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.color = color
        self.createdAt = createdAt
        lastUsedAt = createdAt
    }

    /// 集合和其中库条目的数量，用于侧边栏和菜单。
    public struct Summary: Equatable, Identifiable, Sendable {
        public let collection: ItemCollection
        /// 集合中没有删除的库条目数。
        public let itemCount: Int
        public var id: UUID { collection.id }
    }
}

extension ItemCollection: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "itemCollection"

    public enum Columns {
        public static let rowID = Column(CodingKeys.rowID)
        public static let id = Column(CodingKeys.id)
        public static let name = Column(CodingKeys.name)
        public static let color = Column(CodingKeys.color)
        public static let lastUsedAt = Column(CodingKeys.lastUsedAt)
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        rowID = inserted.rowID
    }
}

// MARK: - 数据库

extension AppDatabase {
    /// ST-24：集合表和成员表。删除集合或彻底删除条目时，成员关系由外键一起删除。
    static func createCollectionTables(_ db: Database) throws {
        try db.create(table: ItemCollection.databaseTableName) { t in
            t.primaryKey("rowID", .integer)
            t.column("id", .blob).notNull().unique()
            t.column("name", .text).notNull()
            t.column("createdAt", .datetime).notNull()
            t.column("lastUsedAt", .datetime).notNull()
        }
        try db.create(table: "collectionItem") { t in
            t.column("collectionRowID", .integer).notNull()
                .references(ItemCollection.databaseTableName, onDelete: .cascade)
            t.column("itemRowID", .integer).notNull().references("item", onDelete: .cascade).indexed()
            t.column("addedAt", .datetime).notNull()
            t.primaryKey(["collectionRowID", "itemRowID"])
        }
    }

    /// D-87：集合增加颜色。已有的集合从固定的顺序依次取色，不用 `automaticOrder`：迁移发布后不能再变。
    static func addCollectionColor(_ db: Database) throws {
        try db.alter(table: ItemCollection.databaseTableName) { t in
            t.add(column: "color", .text).notNull().defaults(to: "blue")
        }
        let colors = ["blue", "orange", "green", "purple", "pink", "teal", "red", "amber", "indigo", "gray"]
        let rowIDs = try Int64.fetchAll(db, sql: "SELECT rowID FROM itemCollection ORDER BY createdAt, rowID")
        for (index, rowID) in rowIDs.enumerated() {
            try db.execute(
                sql: "UPDATE itemCollection SET color = ? WHERE rowID = ?",
                arguments: [colors[index % colors.count], rowID])
        }
    }

    /// 集合中条目的 rowID（顶层条目），Search 按集合筛选时使用。`?` 是集合的 `id`。
    public static let collectionMemberRowIDs = """
        SELECT collectionItem.itemRowID FROM collectionItem
        JOIN itemCollection ON itemCollection.rowID = collectionItem.collectionRowID
        WHERE itemCollection.id = ?
        """

    /// 所有集合，按名称排列（ST-24）。
    public func collections() throws -> [ItemCollection] {
        try writer.read { db in try Self.collections(in: db) }
    }

    package static func collections(in db: Database) throws -> [ItemCollection] {
        try ItemCollection.fetchAll(db).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 所有集合和其中的条目数；数据库变化时给出新的结果（侧边栏、「库 ▾」菜单、投放态用）。
    public func observeCollections() -> AsyncValueObservation<[ItemCollection.Summary]> {
        ValueObservation.trackingConstantRegion { db in
            let counts = try Row.fetchAll(
                db,
                sql: """
                    SELECT collectionItem.collectionRowID AS rowID, COUNT(*) AS count FROM collectionItem
                    JOIN item ON item.rowID = collectionItem.itemRowID
                    WHERE item.zone = ? AND item.deletedAt IS NULL AND item.parentRowID IS NULL
                    GROUP BY collectionItem.collectionRowID
                    """,
                arguments: [Zone.library.rawValue]
            ).reduce(into: [Int64: Int]()) { $0[$1["rowID"]] = $1["count"] }
            return try Self.collections(in: db).map {
                ItemCollection.Summary(collection: $0, itemCount: $0.rowID.flatMap { counts[$0] } ?? 0)
            }
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// D-87：每个条目显示哪个集合的颜色，键是条目的 rowID（顶层条目）。条目在多个集合中时取最近加入的一个。
    /// 数据库变化时给出新的结果；只查成员表，条目本身的变化（如每次复制）不会触发。
    public func observeCollectionMemberships() -> AsyncValueObservation<[Int64: ItemCollection.ID]> {
        ValueObservation.trackingConstantRegion { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT collectionItem.itemRowID AS itemRowID, itemCollection.id AS collectionID
                    FROM collectionItem
                    JOIN itemCollection ON itemCollection.rowID = collectionItem.collectionRowID
                    ORDER BY collectionItem.addedAt, collectionItem.collectionRowID
                    """
            ).reduce(into: [Int64: ItemCollection.ID]()) { $0[$1["itemRowID"]] = $1["collectionID"] }
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// D-87：新集合默认的颜色：用得最少的颜色中，自动取色时排在最前的一个。
    public func nextCollectionColor() throws -> CollectionColor {
        try writer.read { db in try Self.nextCollectionColor(in: db) }
    }

    private static func nextCollectionColor(in db: Database) throws -> CollectionColor {
        let counts = try ItemCollection.fetchAll(db).reduce(into: [CollectionColor: Int]()) {
            $0[$1.color, default: 0] += 1
        }
        // min(by:) 在并列时返回靠前的一个
        return CollectionColor.automaticOrder.min { counts[$0, default: 0] < counts[$1, default: 0] } ?? .blue
    }

    /// ST-24：新建集合。`color` 为 nil 时自动取色（D-87）。
    @discardableResult
    public func createCollection(
        named name: String, color: CollectionColor? = nil, at date: Date = .now
    ) throws -> ItemCollection {
        try writer.write { db in try Self.createCollection(named: name, color: color, at: date, in: db) }
    }

    package static func createCollection(
        named name: String, color: CollectionColor? = nil, at date: Date = .now, in db: Database
    ) throws -> ItemCollection {
        let color = try color ?? Self.nextCollectionColor(in: db)
        return try ItemCollection(name: name, color: color, createdAt: date).inserted(db)
    }

    /// ST-24、D-87：修改集合的名称和颜色。
    public func updateCollection(_ id: ItemCollection.ID, name: String, color: CollectionColor) throws {
        try writer.write { db in
            _ = try ItemCollection.filter(ItemCollection.Columns.id == id).updateAll(
                db, ItemCollection.Columns.name.set(to: name), ItemCollection.Columns.color.set(to: color.rawValue))
        }
    }

    /// ST-24：删除集合，其中的条目不受影响。
    public func deleteCollection(_ id: ItemCollection.ID) throws {
        try writer.write { db in
            _ = try ItemCollection.filter(ItemCollection.Columns.id == id).deleteAll(db)
        }
    }

    /// ST-24：把条目加入集合，已经在集合中的不变。只记录顶层条目（堆整体加入，ST-05）；调用前条目应已钉住到库。
    /// 返回新加入的条目，撤销时只移出它们。
    @discardableResult
    public func addItems(_ ids: [Item.ID], to collection: ItemCollection.ID, at date: Date = .now) throws -> [Item.ID] {
        try writer.write { db in try Self.addItems(ids, to: collection, at: date, in: db) }
    }

    package static func addItems(
        _ ids: [Item.ID], to collection: ItemCollection.ID, at date: Date = .now, in db: Database
    ) throws -> [Item.ID] {
        guard
            var target = try ItemCollection.filter(ItemCollection.Columns.id == collection).fetchOne(db),
            let collectionRowID = target.rowID
        else { return [] }
        let items = try Row.fetchAll(
            db,
            Item.select(Item.Columns.rowID, Item.Columns.id)
                .filter(ids.contains(Item.Columns.id) && Item.Columns.parentRowID == nil))
        var added: [Item.ID] = []
        for row in items {
            try db.execute(
                sql: "INSERT OR IGNORE INTO collectionItem (collectionRowID, itemRowID, addedAt) VALUES (?, ?, ?)",
                arguments: [collectionRowID, row["rowID"] as Int64, date])
            if db.changesCount > 0 { added.append(row["id"]) }
        }
        target.lastUsedAt = date
        try target.update(db, columns: ["lastUsedAt"])
        return added
    }

    /// ST-24：把条目移出集合，条目本身不受影响。返回移出的条目数。
    @discardableResult
    public func removeItems(_ ids: [Item.ID], from collection: ItemCollection.ID) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        return try writer.write { db in
            let placeholders = ids.map { _ in "?" }.joined(separator: ", ")
            try db.execute(
                sql: """
                    DELETE FROM collectionItem
                    WHERE collectionRowID = (SELECT rowID FROM itemCollection WHERE id = ?)
                        AND itemRowID IN (SELECT rowID FROM item WHERE id IN (\(placeholders)))
                    """,
                arguments: StatementArguments([collection] + ids))
            return db.changesCount
        }
    }

    /// 包含这些条目中每一个的集合：右键菜单「加入集合 ▸」中给已经加入的集合打勾。
    public func collectionIDs(containingAll ids: [Item.ID]) throws -> Set<ItemCollection.ID> {
        guard !ids.isEmpty else { return [] }
        return try writer.read { db in
            let placeholders = ids.map { _ in "?" }.joined(separator: ", ")
            return try Set(
                UUID.fetchAll(
                    db,
                    sql: """
                        SELECT itemCollection.id FROM itemCollection
                        JOIN collectionItem ON collectionItem.collectionRowID = itemCollection.rowID
                        JOIN item ON item.rowID = collectionItem.itemRowID
                        WHERE item.id IN (\(placeholders))
                        GROUP BY itemCollection.rowID HAVING COUNT(DISTINCT item.rowID) = ?
                        """,
                    arguments: StatementArguments(ids.map { $0 as any DatabaseValueConvertible } + [Set(ids).count])))
        }
    }
}
