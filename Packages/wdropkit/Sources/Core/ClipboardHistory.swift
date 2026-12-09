import Foundation
import GRDB

/// 剪贴板记录的保存和清理（PRD-04 §3、§6）。
extension AppDatabase {
    /// 保存一次复制（CB-05）：剪贴板记录中已有同样的内容时，不新增条目，而是把原条目移到最前，
    /// 并更新时间和来源 App；否则写入新条目。`files` 是一次复制多个文件时的子条目（ST-05）。
    ///
    /// 只和剪贴板中的条目比较：已经钉住到库的内容再复制一次时，剪贴板中会有一条新的记录。
    /// CB-17：恢复待保存记录时打开 `preservingNewerCopies`，已经保存的同一次捕获不再更新，
    /// 相同内容的较新复制也不能被旧记录倒退时间和来源。
    @discardableResult
    public func saveClipboardItem(
        _ item: Item, representations: [Representation.Content] = [], files: [Item] = [],
        preservingNewerCopies: Bool = false
    ) throws -> Item {
        try writer.write { db in
            try Self.saveClipboardItem(
                item, representations: representations, files: files,
                preservingNewerCopies: preservingNewerCopies, in: db)
        }
    }

    /// CB-17：临时磁盘记录的保存与完成凭据处于同一个事务。
    /// 捕获可能去重到另一个条目，必须按捕获 ID 记完成状态；用户之后编辑、钉住或删除目标也不能重放。
    public func savePendingClipboardItem(
        _ item: Item, representations: [Representation.Content] = [], files: [Item] = []
    ) throws {
        try writer.write { db in
            if try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM clipboardSaveReceipt WHERE captureID = ?)",
                arguments: [item.id]) == true
            {
                return
            }
            _ = try Self.saveClipboardItem(
                item, representations: representations, files: files, preservingNewerCopies: true, in: db)
            try db.execute(sql: "INSERT INTO clipboardSaveReceipt (captureID) VALUES (?)", arguments: [item.id])
        }
    }

    /// 临时文件成功删除后再删除完成凭据。凭据不包含剪贴板内容。
    public func removePendingClipboardReceipt(captureID: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM clipboardSaveReceipt WHERE captureID = ?", arguments: [captureID])
        }
    }

    /// 完整读取临时目录后清理已没有对应文件的凭据；恢复失败或目录不可读时不能调用。
    public func reconcilePendingClipboardReceipts(keeping captureIDs: Set<UUID>) throws {
        try writer.write { db in
            for id in try UUID.fetchAll(db, sql: "SELECT captureID FROM clipboardSaveReceipt")
            where !captureIDs.contains(id) {
                try db.execute(sql: "DELETE FROM clipboardSaveReceipt WHERE captureID = ?", arguments: [id])
            }
        }
    }

    private static func saveClipboardItem(
        _ item: Item, representations: [Representation.Content], files: [Item],
        preservingNewerCopies: Bool, in db: Database
    ) throws -> Item {
        if preservingNewerCopies, let existing = try Item.filter(Item.Columns.id == item.id).fetchOne(db) {
            // 数据库提交成功但临时文件尚未删除时退出；保留用户后续的编辑、钉住或删除。
            return existing
        }
        if let contentHash = item.contentHash {
            let candidates = try Item.all().visible(in: .clipboard)
                .filter(Item.Columns.contentHash == contentHash).fetchCursor(db)
            while var existing = try candidates.next() {
                // CB-05、ST-13：成员状态可能与保存的指纹不符，旧版本也可能留下残缺记录。
                // 比较当前成员后才能复用；只剩一个成员的堆与单文件捕获按相同内容处理。
                if existing.isFile || item.isFile {
                    let members =
                        existing.isStack
                        ? try Item.filter(Item.Columns.parentRowID == existing.rowID)
                            .order(Item.Columns.rowID).fetchAll(db) : [existing]
                    let incoming = files.isEmpty ? [item] : files
                    guard existing.isFile, item.isFile,
                        members.map(\.lastKnownPath) == incoming.map(\.lastKnownPath),
                        members.allSatisfy({
                            $0.deletedAt == nil && $0.zone == .clipboard && $0.storage == .reference
                        })
                    else { continue }
                }
                if preservingNewerCopies, existing.createdAt >= item.createdAt { return existing }
                let sourceNameChanged = existing.sourceAppName != item.sourceAppName
                existing.createdAt = item.createdAt
                // 再次复制是一次新的捕获，按新的时间判断是否自动分类（D-46）
                existing.addedAt = nil
                existing.sourceApp = item.sourceApp
                existing.sourceAppName = item.sourceAppName
                // CB-15：旧记录也采用本次的自动识别结果；D-36：用户手动标记或取消标记的优先。
                existing.isSensitive = existing.sensitivityOverride ?? item.isSensitive
                var columns = ["createdAt", "addedAt", "sourceApp", "isSensitive"]
                if sourceNameChanged { columns.append("sourceAppName") }
                try existing.update(db, columns: columns)
                return existing
            }
        }
        if !files.isEmpty {
            return try Self.insert(item, files: files, in: db)
        }
        return try Self.insert(item, representations: representations, in: db)
    }

    /// 按保留策略清理剪贴板记录（CB-30、CB-31）：删除早于 `date` 的条目，再从最旧的开始删除超出 `count` 的条目。
    /// `date` 为 nil 表示永久保留。敏感内容另外删除早于 `sensitiveDate` 的（CB-15），nil 表示不单独删除。
    /// 总大小超过 `totalSize` 字节时，先从最旧的图片和文件开始删除，还超出时再删除最旧的其他条目（CB-32）。
    /// 同时彻底删除在 `deletedBefore` 之前标记删除、已经过了撤销期的条目（CB-34）。
    /// 只处理剪贴板中的条目，钉住到库的不受影响。返回删除的条目数。
    @discardableResult
    public func trimClipboardHistory(
        olderThan date: Date?, keepingAtMost count: Int, sensitiveOlderThan sensitiveDate: Date? = nil,
        totalSizeAtMost totalSize: Int64? = nil, purgingDeletedBefore deletedBefore: Date = .distantPast
    ) throws -> Int {
        try writer.write { db in
            let history = Item.all().visible(in: .clipboard)
            // ST-23：堆的保留期限由父条目决定，子条目由外键级联删除。
            // 旧版本钉住时可能留下 zone 仍为 clipboard 的子条目，也不能据此提前清理库中的文件。
            var deleted = try Item.filter(
                Item.Columns.zone == Zone.clipboard.rawValue && Item.Columns.deletedAt < deletedBefore
                    && Item.Columns.parentRowID == nil
            ).deleteAll(db)
            if let date {
                deleted += try history.filter(Item.Columns.createdAt < date).deleteAll(db)
            }
            if let sensitiveDate {
                deleted += try history.filter(Item.Columns.isSensitive && Item.Columns.createdAt < sensitiveDate)
                    .deleteAll(db)
            }
            let overflow = history.select(Item.Columns.rowID).limit(-1, offset: count)
            deleted += try Item.filter(overflow.contains(Item.Columns.rowID)).deleteAll(db)
            if let totalSize {
                deleted += try Self.trimClipboardHistory(toTotalSize: totalSize, in: db)
            }
            if deleted > 0 {
                try Self.deleteUnusedSiteIcons(in: db)
            }
            return deleted
        }
    }

    /// CB-32：剪贴板记录占用的空间，即保存的各种格式的大小之和。Finder 中复制的文件是引用，不占空间。
    /// 撤销期内的条目很快会被彻底删除，不计入。
    public func clipboardHistorySize() throws -> Int64 {
        try writer.read { db in
            try Self.clipboardHistorySize(in: db)
        }
    }

    private static func clipboardHistorySize(in db: Database) throws -> Int64 {
        try Int64.fetchOne(
            db,
            sql: """
                SELECT COALESCE(SUM(rs.totalBytes), 0)
                FROM item
                JOIN itemRepSize rs ON rs.itemRowID = item.rowID
                WHERE item.zone = 'clipboard' AND item.deletedAt IS NULL AND item.parentRowID IS NULL
                """) ?? 0
    }

    /// 剪贴板中每个占用空间的顶层条目；图片和文件排在前面，再按从旧到新排列（CB-32 的删除顺序）。
    private static let clipboardSizedItems = """
        SELECT item.rowID,
            (item.kind = 'image' OR item.storage != 'copy' OR item.blobHash IS NOT NULL OR item.isStack) AS isImageOrFile,
            rs.totalBytes AS size
        FROM item
        JOIN itemRepSize rs ON rs.itemRowID = item.rowID
        WHERE item.zone = 'clipboard' AND item.deletedAt IS NULL AND item.parentRowID IS NULL AND rs.totalBytes > 0
        ORDER BY isImageOrFile DESC, item.createdAt, item.rowID
        """

    private static func trimClipboardHistory(toTotalSize maximum: Int64, in db: Database) throws -> Int {
        var total = try clipboardHistorySize(in: db)
        guard total > maximum else { return 0 }
        let cursor = try Row.fetchCursor(db, sql: clipboardSizedItems)
        var removed: [Int64] = []
        while total > maximum, let row = try cursor.next() {
            let size: Int64 = row["size"]
            removed.append(row["rowID"])
            total -= size
        }
        guard !removed.isEmpty else { return 0 }
        return try Item.filter(removed.contains(Item.Columns.rowID)).deleteAll(db)
    }

    /// 清空剪贴板记录（CB-13）：彻底删除 `date` 之后记录的条目，nil 表示全部；不能撤销，调用前先请用户确认。
    /// 钉住到库的条目不受影响。返回删除的条目数。
    @discardableResult
    public func clearClipboardHistory(since date: Date?) throws -> Int {
        try writer.write { db in
            var history = Item.filter(Item.Columns.zone == Zone.clipboard.rawValue && Item.Columns.parentRowID == nil)
            if let date {
                history = history.filter(Item.Columns.createdAt >= date)
            }
            // 堆中的文件由外键一起删除
            let deleted = try history.deleteAll(db)
            try Self.deleteUnusedSiteIcons(in: db)
            return deleted
        }
    }

    /// CB-15、D-36：用户在右键菜单中标记或取消敏感内容。取消后正常显示、可以分类，也不再按敏感内容自动删除。
    @discardableResult
    public func setSensitive(_ isSensitive: Bool, for ids: [Item.ID]) throws -> Int {
        try writer.write { db in
            try Item.filter(ids.contains(Item.Columns.id)).updateAll(
                db,
                Item.Columns.isSensitive.set(to: isSensitive),
                Item.Columns.sensitivityOverride.set(to: isSensitive))
        }
    }

    /// CB-15、CB-30：磁盘缩略图缓存对账用，返回所有当前有效、未删除、非敏感图片条目的内容指纹。
    public func activeImageContentHashes() throws -> Set<String> {
        try writer.read { db in
            let hashes = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT contentHash FROM item
                    WHERE deletedAt IS NULL AND isSensitive = 0 AND kind = ? AND contentHash IS NOT NULL
                    """,
                arguments: [ItemKind.image.rawValue])
            return Set(hashes)
        }
    }

    /// CB-15、D-36：磁盘缩略图落盘前后核对条目仍未删除、非敏感且内容未变，避免写盘与删除/标敏感竞态。
    public func isImageEligibleForDiskThumbnail(id: Item.ID, contentHash: String) throws -> Bool {
        try writer.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM item
                        WHERE id = ? AND deletedAt IS NULL AND isSensitive = 0 AND kind = ? AND contentHash = ?
                    )
                    """,
                arguments: [id, ItemKind.image.rawValue, contentHash]) ?? false
        }
    }
}
