import Foundation
import GRDB

/// 暂存和库的定期清理（PRD-02 §5、§6、§11）。内容库中的文件由 Storage 按 `blobHashesInUse` 清理。
extension AppDatabase {
    /// PRD-02 §10：只读取待检查的顶层引用；挂载事件不加载无关的剪贴板正文。
    public func referenceItems(in zone: Zone? = nil) throws -> [Item] {
        try writer.read { db in
            var request = Item.filter(
                Column("storage") == StorageMode.reference.rawValue
                    && Item.Columns.deletedAt == nil && Item.Columns.parentRowID == nil)
            if let zone { request = request.filter(Item.Columns.zone == zone.rawValue) }
            return try request.fetchAll(db)
        }
    }

    /// PRD-02 §10：只提交引用检查产生的字段，不覆盖并发的存储方式转换、重新定位、删除或使用记录。
    /// 文件系统检查在事务外进行，写入时必须重新核对它仍然指向被检查的位置。
    public func updateReferenceHealth(_ checked: Item, checkedFrom snapshot: Item) throws -> ReferenceHealth? {
        try writer.write { db in
            guard var current = try Item.filter(Item.Columns.id == snapshot.id).fetchOne(db),
                current.storage == .reference, !current.isStack
            else { return nil }
            guard current.bookmark == snapshot.bookmark, current.lastKnownPath == snapshot.lastKnownPath else {
                return current.health
            }
            let previous = current
            current.health = checked.health
            current.bookmark = checked.bookmark
            current.lastKnownPath = checked.lastKnownPath
            // ST-25：用户起的名称不跟着文件名变
            if current.title == snapshot.title, !current.isRenamed { current.title = checked.title }
            if current.lastKnownPath != previous.lastKnownPath {
                current.searchText = [current.lastKnownPath ?? "", current.excerpt ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: "\n")
            }
            // SE-02：离线/失联时没有提取到正文，引用恢复后重新排队；正常的空文档不反复提取。
            if current.health == .ok, previous.health != .ok, current.excerpt == nil {
                current.extractedAt = nil
            }
            // SE-07：同样，失联时没有识别到文字的图片，恢复后重新识别。
            if current.health == .ok, previous.health != .ok, current.kind == .image, current.recognizedText == nil {
                current.recognizedAt = nil
            }
            if current != previous {
                var columns: [String] = []
                if current.health != previous.health { columns.append("health") }
                if current.bookmark != previous.bookmark { columns.append("bookmark") }
                if current.lastKnownPath != previous.lastKnownPath { columns.append("lastKnownPath") }
                if current.title != previous.title { columns.append("title") }
                if current.searchText != previous.searchText { columns.append("searchText") }
                if current.extractedAt != previous.extractedAt { columns.append("extractedAt") }
                if current.recognizedAt != previous.recognizedAt { columns.append("recognizedAt") }
                try current.update(db, columns: columns)
            }
            return current.health
        }
    }

    /// SE-02、PRD-02 §8：重新定位后重建正文索引，保留事务中最新的分类、使用记录等字段。
    public func relocateReference(_ id: Item.ID, bookmark: Data, path: String, title: String) throws {
        try writer.write { db in
            guard var item = try Item.filter(Item.Columns.id == id).fetchOne(db),
                item.storage == .reference, !item.isStack
            else { return }
            item.bookmark = bookmark
            item.lastKnownPath = path
            if !item.isRenamed { item.title = title }
            item.health = .ok
            item.searchText = path
            item.extractedAt = nil
            // SE-07：指向的可能已是另一张图片，重新识别
            item.recognizedText = nil
            item.recognizedAt = nil
            // CB-05：独立引用可能在钉住期间重新定位，回到剪贴板后按当前位置去重。
            if item.contentHash != nil { item.contentHash = ContentFingerprint.hash(filePaths: [path]) }
            try item.update(
                db,
                columns: [
                    "bookmark", "lastKnownPath", "title", "health", "searchText", "extractedAt",
                    "recognizedText", "recognizedAt", "contentHash",
                ])
            // ST-13、SE-02：重新定位展开的成员后，同步父堆的名称、检索内容和文件组指纹。
            if let parent = item.parentRowID { try Self.refreshStacks([parent], in: db) }
        }
    }

    /// PRD-02 §10：按事务中的最新子条目汇总整堆状态，不能把检查开始时的旧引用写回已转换的堆。
    public func refreshReferenceStackHealth(_ id: Item.ID) throws -> ReferenceHealth? {
        try writer.write { db in
            guard
                let stack = try Row.fetchOne(
                    db,
                    sql: "SELECT rowID, storage, isStack, health FROM item WHERE id = ?",
                    arguments: [id]),
                (stack["storage"] as String?) == StorageMode.reference.rawValue,
                (stack["isStack"] as Bool) == true
            else { return nil }
            let rowID: Int64 = stack["rowID"]
            let currentHealth = (stack["health"] as String?).flatMap(ReferenceHealth.init)
            let states = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT health FROM item WHERE parentRowID = ? AND health IS NOT NULL",
                arguments: [rowID])
            let health: ReferenceHealth =
                states.contains(ReferenceHealth.missing.rawValue)
                ? .missing : states.contains(ReferenceHealth.unavailable.rawValue) ? .unavailable : .ok
            if currentHealth != health {
                try db.execute(
                    sql: "UPDATE item SET health = ? WHERE rowID = ?", arguments: [health.rawValue, rowID])
            }
            return health
        }
    }

    /// ST-11：彻底删除闲置的暂存条目（最后一次使用早于 `idleBefore`；nil 表示不按闲置清理），
    /// 以及在 `deletedBefore` 之前删除、已经过了撤销期的暂存条目（ST-14）。堆中的文件由外键一起删除。返回删除的条目数。
    @discardableResult
    public func purgeShelf(idleBefore: Date?, deletedBefore: Date) throws -> Int {
        try writer.write { db in
            let shelf = Item.filter(Item.Columns.zone == Zone.shelf.rawValue && Item.Columns.parentRowID == nil)
            var deleted = try shelf.filter(Item.Columns.deletedAt < deletedBefore).deleteAll(db)
            if let idleBefore {
                deleted += try shelf.filter(Item.Columns.deletedAt == nil && Item.Columns.lastUsedAt < idleBefore)
                    .deleteAll(db)
            }
            return deleted
        }
    }

    /// ST-23：彻底删除在 `date` 之前进入「最近删除」的库条目。返回删除的条目数。
    @discardableResult
    public func purgeRecentlyDeleted(before date: Date) throws -> Int {
        try writer.write { db in
            try Item.filter(
                Item.Columns.zone == Zone.library.rawValue && Item.Columns.parentRowID == nil
                    && Item.Columns.deletedAt < date
            ).deleteAll(db)
        }
    }

    /// ST-50：还有条目在使用的内容。包括「最近删除」中的条目，它们还可以恢复。
    public func blobHashesInUse() throws -> Set<String> {
        try writer.read { db in
            try Set(String.fetchAll(db, sql: "SELECT DISTINCT blobHash FROM item WHERE blobHash IS NOT NULL"))
        }
    }

    /// 使用同一份内容的条目数（ST-50）：放回并删除记录后，确认没有其他条目使用才能清除库内拷贝。
    public func itemCount(withBlobHash hash: String) throws -> Int {
        try writer.read { db in
            try Item.filter(Column("blobHash") == hash).fetchCount(db)
        }
    }
}
