import Foundation
import GRDB

/// U-07、MW-01：侧边栏按顶层条目计数，文件堆只算一项。
public struct SidebarCounts: Equatable, Sendable {
    public var library: Int = 0
    public var recentlyDeleted: Int = 0
    public var clipboard: Int = 0

    public init(library: Int = 0, recentlyDeleted: Int = 0, clipboard: Int = 0) {
        self.library = library
        self.recentlyDeleted = recentlyDeleted
        self.clipboard = clipboard
    }
}

/// ST-53：存储页面中按条目统计的占用（见 `ItemRow.storedSize`）。磁盘上各个目录的实际大小由 Storage 读取。
public struct StorageUsage: Equatable, Sendable {
    /// 条目数和占用的字节数。
    public struct Bucket: Equatable, Sendable {
        public var count = 0
        public var bytes: Int64 = 0

        public init(count: Int = 0, bytes: Int64 = 0) {
            self.count = count
            self.bytes = bytes
        }

        mutating func add(_ bytes: Int64) {
            count += 1
            self.bytes += bytes
        }
    }

    /// 区域；「最近删除」单独统计（ST-23）。
    public enum Area: CaseIterable, Hashable, Sendable {
        case clipboard, shelf, library, recentlyDeleted
    }

    public var areas: [Area: Bucket] = [:]
    /// 按类型统计，只算占用空间的条目，「最近删除」也算在内。
    public var kinds: [ItemKind: Bucket] = [:]
    /// 占用空间最大的条目，`size` 是占用的字节数。
    public var largest: [ItemRow] = []
    /// 清理建议：暂存中闲置的、占用空间的条目。
    public var idleShelf = Bucket()
    /// 清理建议：闲置的暂存条目，清理时使用。
    public var idleShelfIDs: [Item.ID] = []

    public init() {}

    public var totalBytes: Int64 { areas.values.reduce(0) { $0 + $1.bytes } }
}

extension AppDatabase {
    /// U-07、MW-01：三次覆盖索引范围计数，不加载条目内容也不扫描整张表。
    public func observeSidebarCounts() -> AsyncValueObservation<SidebarCounts> {
        ValueObservation.trackingConstantRegion { db in
            let library =
                try Int.fetchOne(
                    db,
                    sql:
                        "SELECT COUNT(*) FROM item WHERE parentRowID IS NULL AND zone = 'library' AND deletedAt IS NULL"
                ) ?? 0
            let recentlyDeleted =
                try Int.fetchOne(
                    db,
                    sql:
                        "SELECT COUNT(*) FROM item WHERE parentRowID IS NULL AND zone = 'library' AND deletedAt IS NOT NULL"
                ) ?? 0
            let clipboard =
                try Int.fetchOne(
                    db,
                    sql:
                        "SELECT COUNT(*) FROM item WHERE parentRowID IS NULL AND zone = 'clipboard' AND deletedAt IS NULL"
                ) ?? 0
            return SidebarCounts(library: library, recentlyDeleted: recentlyDeleted, clipboard: clipboard)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// ST-53：存储页面打开时持续统计，数据库变化时重新统计。
    public func observeStorageUsage(idleShelfBefore: Date) -> AsyncValueObservation<StorageUsage> {
        ValueObservation.trackingConstantRegion { db in
            // 即使打开时库为空导致第二条最大条目查询未执行，仍需追踪整表列（含 title 改名刷新）。
            try db.registerAccess(to: Item.all())
            return try Self.storageUsage(idleShelfBefore: idleShelfBefore, largestCount: 10, in: db)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// ST-53：按区域和类型统计占用，最大的 `largestCount` 个条目，以及在 `idleShelfBefore` 之后没用过的暂存条目。
    /// 撤销期内的剪贴板和暂存条目很快会被彻底删除，不计入；堆中的子条目算在堆里。
    public func storageUsage(idleShelfBefore: Date, largestCount: Int = 10) throws -> StorageUsage {
        try writer.read { db in
            try Self.storageUsage(idleShelfBefore: idleShelfBefore, largestCount: largestCount, in: db)
        }
    }

    private static func storageUsage(idleShelfBefore: Date, largestCount: Int, in db: Database) throws
        -> StorageUsage
    {
        let visible = """
            item.parentRowID IS NULL AND (item.deletedAt IS NULL OR item.zone = '\(Zone.library.rawValue)')
            """
        var usage = StorageUsage()
        // 单趟统计同时维护最大的 largestCount 个 rowID，避免对整表再执行一遍全表 storedSize 排序。
        var topLargest: [(rowID: Int64, bytes: Int64)] = []
        topLargest.reserveCapacity(max(0, largestCount) + 1)
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT item.rowID, item.id, item.zone, item.kind, item.deletedAt IS NOT NULL AS isDeleted, item.lastUsedAt,
                    \(ItemRow.storedSize) AS stored
                FROM item WHERE \(visible)
                """)
        while let row = try rows.next() {
            let bytes: Int64 = row["stored"]
            let zone = (row["zone"] as String?).flatMap(Zone.init) ?? .clipboard
            let isDeleted: Bool = row["isDeleted"]
            let area: StorageUsage.Area =
                switch zone {
                case _ where isDeleted: .recentlyDeleted
                case .clipboard: .clipboard
                case .shelf: .shelf
                case .library: .library
                }
            usage.areas[area, default: .init()].add(bytes)
            guard bytes > 0 else { continue }
            if largestCount > 0 {
                if topLargest.count < largestCount || bytes > topLargest.last!.bytes {
                    let entry = (rowID: row["rowID"] as Int64, bytes: bytes)
                    let insertIndex = topLargest.firstIndex { $0.bytes < bytes } ?? topLargest.endIndex
                    topLargest.insert(entry, at: insertIndex)
                    if topLargest.count > largestCount { topLargest.removeLast() }
                }
            }
            if let kind = (row["kind"] as String?).flatMap(ItemKind.init) {
                usage.kinds[kind, default: .init()].add(bytes)
            }
            if area == .shelf, let lastUsedAt = row["lastUsedAt"] as Date?, lastUsedAt < idleShelfBefore {
                usage.idleShelf.add(bytes)
                usage.idleShelfIDs.append(row["id"])
            }
        }
        if !topLargest.isEmpty {
            let placeholders = databaseQuestionMarks(count: topLargest.count)
            let rowIDs = topLargest.map(\.rowID)
            let fetched = try Row.fetchAll(
                db,
                sql: """
                    SELECT \(try ItemRow.selection(in: db, size: ItemRow.storedSize))
                    FROM item WHERE item.rowID IN (\(placeholders))
                    """,
                arguments: StatementArguments(rowIDs)
            ).map(ItemRow.init)
            let byRowID = Dictionary(
                uniqueKeysWithValues: fetched.compactMap { row in
                    row.item.rowID.map { ($0, row) }
                })
            usage.largest = rowIDs.compactMap { byRowID[$0] }.filter { $0.size > 0 }
        }
        return usage
    }
}
