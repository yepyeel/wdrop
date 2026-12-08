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
    /// U-07、MW-01：一次查询读取三个计数，不加载条目内容。
    public func observeSidebarCounts() -> some AsyncSequence<SidebarCounts, any Error> {
        ValueObservation.tracking { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*) FILTER (WHERE zone = 'library' AND deletedAt IS NULL) AS library,
                               COUNT(*) FILTER (WHERE zone = 'library' AND deletedAt IS NOT NULL) AS recentlyDeleted,
                               COUNT(*) FILTER (WHERE zone = 'clipboard' AND deletedAt IS NULL) AS clipboard
                        FROM item WHERE parentRowID IS NULL
                        """)
            else { return SidebarCounts() }
            return SidebarCounts(
                library: row["library"], recentlyDeleted: row["recentlyDeleted"], clipboard: row["clipboard"])
        }
        .removeDuplicates()
        .values(in: writer)
    }

    /// ST-53：存储页面打开时持续统计，数据库变化时重新统计。
    public func observeStorageUsage(idleShelfBefore: Date) -> some AsyncSequence<StorageUsage, any Error> {
        ValueObservation.tracking { db in
            try Self.storageUsage(idleShelfBefore: idleShelfBefore, largestCount: 10, in: db)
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
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT item.id, item.zone, item.kind, item.deletedAt IS NOT NULL AS isDeleted, item.lastUsedAt,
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
            if let kind = (row["kind"] as String?).flatMap(ItemKind.init) {
                usage.kinds[kind, default: .init()].add(bytes)
            }
            if area == .shelf, let lastUsedAt = row["lastUsedAt"] as Date?, lastUsedAt < idleShelfBefore {
                usage.idleShelf.add(bytes)
                usage.idleShelfIDs.append(row["id"])
            }
        }
        usage.largest = try Row.fetchAll(
            db,
            sql: """
                SELECT \(try ItemRow.selection(in: db, size: ItemRow.storedSize))
                FROM item WHERE \(visible)
                ORDER BY rowSize DESC LIMIT ?
                """,
            arguments: [largestCount]
        ).map(ItemRow.init).filter { $0.size > 0 }
        return usage
    }
}
