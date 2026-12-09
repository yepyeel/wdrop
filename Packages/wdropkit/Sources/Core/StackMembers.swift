import Foundation
import GRDB

extension AppDatabase {
    /// ST-13：只移除选中的成员。撤销时恢复原堆及其集合，不覆盖其他成员期间的改动。
    public struct StackMembership: Sendable {
        fileprivate let parent: Item
        fileprivate let fileIDs: [Item.ID]
        fileprivate let collections: [(id: ItemCollection.ID, addedAt: Date)]
    }

    public struct Deletion: Sendable {
        public let count: Int
        fileprivate let ids: [Item.ID]
        fileprivate let memberships: [StackMembership]
    }

    /// 展开的子卡片持续观察成员变化；不能只在初次展开时读一次（ST-05、ST-13）。
    public func observeFiles(in stack: Item) -> AsyncValueObservation<[Item]> {
        ValueObservation.trackingConstantRegion { db in
            let parent = Item.select(Item.Columns.rowID).filter(Item.Columns.id == stack.id)
            return try Item.filter(parent.contains(Item.Columns.parentRowID)).order(Item.Columns.rowID).fetchAll(db)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    public func stackMemberships(of ids: [Item.ID]) throws -> [StackMembership] {
        try writer.read { db in try Self.stackMemberships(of: ids, in: db) }
    }

    private static func stackMemberships(of ids: [Item.ID], in db: Database) throws -> [StackMembership] {
        let idSet = Set(ids)
        let selected = try Item.filter(ids.contains(Item.Columns.id)).fetchAll(db)
        let members = selected.filter { $0.parentRowID != nil }
        return try Dictionary(grouping: members, by: { $0.parentRowID! }).compactMap { rowID, files in
            guard let parent = try Item.fetchOne(db, key: rowID), !idSet.contains(parent.id) else { return nil }
            let collections = try Row.fetchAll(
                db,
                sql: """
                    SELECT itemCollection.id, collectionItem.addedAt FROM collectionItem
                    JOIN itemCollection ON itemCollection.rowID = collectionItem.collectionRowID
                    WHERE collectionItem.itemRowID = ?
                    """, arguments: [rowID])
            return StackMembership(
                parent: parent, fileIDs: files.map(\.id),
                collections: collections.map { (id: $0["id"], addedAt: $0["addedAt"]) })
        }
    }

    /// ST-13、ST-23：成员脱离原堆后按自身区域删除，库成员单独进入最近删除，不能藏在活动堆下面。
    /// 整堆删除仍保留原成员关系；两种情况都在一个事务中完成。
    public func deleteReversibly(_ ids: [Item.ID], at date: Date = .now) throws -> Deletion {
        try writer.write { db in
            let memberships = try Self.stackMemberships(of: ids, in: db)
            for membership in memberships {
                try Self.detachMembers(membership.fileIDs, in: db)
            }
            let count = try Self.withChildren(of: ids).updateAll(db, Item.Columns.deletedAt.set(to: date))
            try Self.refreshStacks(memberships.compactMap { $0.parent.rowID }, in: db)
            return Deletion(count: count, ids: ids, memberships: memberships)
        }
    }

    public func undoDeletion(_ deletion: Deletion) throws {
        try writer.write { db in
            _ = try Self.withChildren(of: deletion.ids).updateAll(db, Item.Columns.deletedAt.set(to: nil))
            try Self.restoreStackMemberships(deletion.memberships, for: deletion.ids, in: db)
        }
    }

    /// 恢复分组时只加入存储方式与当前父堆兼容的成员，其他成员保留为独立条目。
    public func restoreStackMemberships(_ memberships: [StackMembership], for ids: [Item.ID]) throws {
        try writer.write { db in try Self.restoreStackMemberships(memberships, for: ids, in: db) }
    }

    /// ST-11、ST-13、CB-33：撤销钉住时区域和分组必须一起恢复，不能让清理读到暂时独立的过期成员。
    /// 只用快照中的 ID、原区域和原时间，保留钉住期间产生的新内容、使用记录和集合状态。
    public func undoPinning(_ items: [Item], memberships: [StackMembership]) throws {
        try writer.write { db in
            for (zone, items) in Dictionary(grouping: items, by: \.zone) {
                _ = try Self.move(items.map(\.id), to: zone, in: db)
            }
            try Self.restoreTimesBeforePinning(items, memberships: memberships, in: db)
            try Self.restoreStackMemberships(memberships, for: items.map(\.id), in: db)
        }
    }

    /// D-90：放回钉住前的时间，否则回到剪贴板后排到最前，保留期限也从钉住时算起。
    /// 堆的成员和 `detachMembers` 一样沿用堆的时间（CB-30）：重新复制只刷新堆，成员自己的时间可能早已过期，
    /// 撤销后成为独立条目时不能被当成过期内容清理。ST-11、CB-24：钉住期间用过的条目不放回，这次使用要算数。
    private static func restoreTimesBeforePinning(
        _ items: [Item], memberships: [StackMembership], in db: Database
    ) throws {
        let parents = memberships.reduce(into: [Item.ID: Item]()) { parents, membership in
            for id in membership.fileIDs { parents[id] = membership.parent }
        }
        for item in items {
            let parent = parents[item.id]
            guard var current = try Item.filter(Item.Columns.id == item.id).fetchOne(db),
                current.lastUsedAt <= max(item.lastUsedAt, parent?.lastUsedAt ?? item.lastUsedAt)
            else { continue }
            current.createdAt = max(item.createdAt, parent?.createdAt ?? item.createdAt)
            current.addedAt = current.createdAt > item.createdAt ? item.addedAt ?? item.createdAt : item.addedAt
            try current.update(db, columns: ["createdAt", "addedAt"])
        }
    }

    private static func restoreStackMemberships(
        _ memberships: [StackMembership], for ids: [Item.ID], in db: Database
    ) throws {
        let idSet = Set(ids)
        for membership in memberships {
            let selected = membership.fileIDs.filter { idSet.contains($0) }
            var files = try Item.filter(selected.contains(Item.Columns.id)).fetchAll(db).filter {
                $0.deletedAt == nil && $0.parentRowID == nil && $0.zone == membership.parent.zone
            }
            guard !files.isEmpty else { continue }
            var parent: Item
            if let existing = try Item.filter(Item.Columns.id == membership.parent.id).fetchOne(db) {
                guard existing.deletedAt == nil, existing.isStack, existing.zone == membership.parent.zone
                else { continue }
                parent = existing
            } else {
                parent = membership.parent
                // 最后一个成员离开后只删除空堆的元数据；撤销时重新分配 rowID，不能覆盖后来占用旧 rowID 的条目。
                parent.rowID = nil
            }
            // ST-13：父堆期间也可能已转为副本，应按当前状态判断，不能仍用钉住前的存储方式拒绝挂回。
            files = files.filter { $0.storage == parent.storage }
            guard !files.isEmpty else { continue }
            if parent.rowID == nil {
                parent = try parent.inserted(db)
                for collection in membership.collections {
                    try db.execute(
                        sql: """
                            INSERT OR IGNORE INTO collectionItem (collectionRowID, itemRowID, addedAt)
                            SELECT rowID, ?, ? FROM itemCollection WHERE id = ?
                            """, arguments: [parent.rowID, collection.addedAt, collection.id])
                }
            }
            _ = try Item.filter(files.map(\.id).contains(Item.Columns.id))
                .updateAll(db, Item.Columns.parentRowID.set(to: parent.rowID))
            // ST-24：重新组成堆后，集合由父条目统一管理，不能留下日后再次脱离时复活的旧关系。
            let fileRowIDs = files.compactMap(\.rowID)
            if !fileRowIDs.isEmpty {
                let placeholders = databaseQuestionMarks(count: fileRowIDs.count)
                try db.execute(
                    sql: "DELETE FROM collectionItem WHERE itemRowID IN (\(placeholders))",
                    arguments: StatementArguments(fileRowIDs))
            }
            // ST-11、CB-30：独立期间的新使用/捕获时间必须带回父堆，不能被父堆旧的期限连带清理。
            for file in files {
                parent.createdAt = max(parent.createdAt, file.createdAt)
                parent.lastUsedAt = max(parent.lastUsedAt, file.lastUsedAt)
            }
            try parent.update(db, columns: ["createdAt", "lastUsedAt"])
            try refreshStacks([parent.rowID!], in: db)
        }
    }

    /// 单个成员改了区域或存储方式时成为独立条目，避免被原堆清理连带删除（ST-13、D-12）。
    static func detachIncompatibleMembers(_ ids: [Item.ID], in db: Database) throws {
        let items = try Item.filter(ids.contains(Item.Columns.id)).fetchAll(db)
        var parents: [Int64] = []
        for item in items {
            guard let rowID = item.parentRowID, let parent = try Item.fetchOne(db, key: rowID),
                item.zone != parent.zone || item.storage != parent.storage
            else { continue }
            try detachMembers([item.id], in: db)
            parents.append(rowID)
        }
        try refreshStacks(parents, in: db)
    }

    /// ST-13、ST-24、D-38：脱离堆的成员继承集合和加入时间，普通恢复和转换存储方式也能保留归属。
    /// 与脱离操作处于同一事务，必须在空堆删除之前复制关系。
    private static func detachMembers(_ ids: [Item.ID], in db: Database) throws {
        for var file in try Item.filter(ids.contains(Item.Columns.id)).fetchAll(db) {
            guard let parentRowID = file.parentRowID, let rowID = file.rowID,
                let parent = try Item.fetchOne(db, key: parentRowID)
            else { continue }
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO collectionItem (collectionRowID, itemRowID, addedAt)
                    SELECT collectionRowID, ?, addedAt FROM collectionItem WHERE itemRowID = ?
                    """, arguments: [rowID, parentRowID])
            // ST-11、CB-05、CB-30：堆的使用和重复捕获只刷新父条目；脱离后仍沿用有效保留时间。
            // D-46：沿用的只是保留时间，放进来的时间不变
            if parent.createdAt > file.createdAt { file.addedAt = file.addedAt ?? file.createdAt }
            file.createdAt = max(file.createdAt, parent.createdAt)
            file.lastUsedAt = max(file.lastUsedAt, parent.lastUsedAt)
            // CB-05：子文件原先只由整堆去重；成为独立引用后需要自己的单文件指纹。
            if file.storage == .reference {
                file.contentHash = file.lastKnownPath.map { ContentFingerprint.hash(filePaths: [$0]) }
            }
            file.parentRowID = nil
            try file.update(db, columns: ["addedAt", "createdAt", "lastUsedAt", "contentHash", "parentRowID"])
        }
    }

    /// 成员减少或改名后同步卡片标题、大小和检索内容；空堆只有元数据，可以移除，绝不删除成员文件。
    /// 堆上汇总的正文摘录、识别文字各自最多保留的字数，和剪贴板写入全文索引的上限一致；更长的部分搜不到。
    /// 几百个文件组成的堆不会在每个成员处理完后反复重建一个超长的索引行。
    static let stackTextLimit = 100_000

    /// 有界按 `\n` 拼接并在 `stackTextLimit` 处停止，避免大堆先构造数 MB 完整中间串再截断。
    static func boundedJoined(_ parts: [String], limit: Int = stackTextLimit) -> String {
        guard !parts.isEmpty, limit > 0 else { return "" }
        var result = ""
        var remaining = limit
        for (index, part) in parts.enumerated() {
            if index > 0 {
                guard remaining > 0 else { break }
                result.append("\n")
                remaining -= 1
            }
            guard remaining > 0 else { break }
            if part.count <= remaining {
                result.append(part)
                remaining -= part.count
            } else {
                result.append(contentsOf: part.prefix(remaining))
                remaining = 0
                break
            }
        }
        return result
    }

    /// SE-02、ST-25：堆的检索内容是每个成员的当前显示名和路径（自定义堆名不包含成员名称），
    /// 再加上成员的正文摘录：堆中的子条目不单独显示，摘录汇总到堆上才能按正文找到整个堆。
    static func stackSearchText(of files: [Item]) -> String {
        stackSearchText(
            names: files.flatMap { [$0.title, $0.lastKnownPath ?? $0.originalPath].compactMap { $0 } },
            excerpts: files.compactMap(\.excerpt))
    }

    private static func stackSearchText(names: [String], excerpts: [String]) -> String {
        let joinedExcerpts = boundedJoined(excerpts, limit: stackTextLimit)
        return (names + [joinedExcerpts]).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// SE-02 升级（v12）：已经提取过的成员不会再进提取队列，已有的堆在这里用保存的摘录补上汇总，不重新读取文件。
    /// 迁移不用 `Item`：以后增加的列在这一步还不存在，只读写这几列。堆的成员都是文件，摘录是路径之后的部分。
    static func addExcerptsToStackSearchText(_ db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT parentRowID, title, lastKnownPath, originalPath, searchText FROM item
                WHERE parentRowID IN (SELECT rowID FROM item WHERE isStack = 1) ORDER BY rowID
                """)
        for (rowID, files) in Dictionary(grouping: rows, by: { $0["parentRowID"] as Int64 }) {
            let names = files.flatMap { file -> [String] in
                let path: String? = file["lastKnownPath"] ?? file["originalPath"]
                return [file["title"], path].compactMap { $0 }
            }
            let excerpts = files.compactMap { file -> String? in
                let parts = (file["searchText"] as String).split(separator: "\n", maxSplits: 1)
                return parts.count == 2 ? String(parts[1]) : nil
            }
            try db.execute(
                sql: "UPDATE item SET searchText = ? WHERE rowID = ?",
                arguments: [stackSearchText(names: names, excerpts: excerpts), rowID])
        }
    }

    /// 某个成员提取或识别完成后，只读取必需列并跳过内容未变化的父堆写入，避免无谓的 FTS 重建。
    static func refreshStackText(_ rowID: Int64, in db: Database) throws {
        guard
            let parent = try Row.fetchOne(
                db,
                sql: "SELECT searchText, recognizedText FROM item WHERE rowID = ? AND isStack = 1",
                arguments: [rowID])
        else { return }
        let memberRows = try Row.fetchAll(
            db,
            sql: """
                SELECT title, lastKnownPath, originalPath, searchText, recognizedText, storage, blobHash, isStack
                FROM item WHERE parentRowID = ? ORDER BY rowID
                """,
            arguments: [rowID])
        guard !memberRows.isEmpty else { return }
        var names: [String] = []
        names.reserveCapacity(memberRows.count * 2)
        var excerpts: [String] = []
        var recognized: [String] = []
        for row in memberRows {
            let title: String = row["title"]
            names.append(title)
            if let path: String = row["lastKnownPath"] ?? row["originalPath"] {
                names.append(path)
            }
            let storage = (row["storage"] as String?).flatMap(StorageMode.init) ?? .copy
            let isFile = storage != .copy || (row["blobHash"] as String?) != nil || (row["isStack"] as Bool)
            let searchText: String = row["searchText"]
            if isFile {
                let parts = searchText.split(separator: "\n", maxSplits: 1)
                if parts.count == 2 { excerpts.append(String(parts[1])) }
            } else if !searchText.isEmpty {
                excerpts.append(searchText)
            }
            if let ocr: String = row["recognizedText"] {
                recognized.append(ocr)
            }
        }
        let newSearchText = stackSearchText(names: names, excerpts: excerpts)
        let newRecognizedText: String? = recognized.isEmpty ? nil : boundedJoined(recognized, limit: stackTextLimit)
        let oldSearchText: String = parent["searchText"]
        let oldRecognizedText: String? = parent["recognizedText"]
        guard newSearchText != oldSearchText || newRecognizedText != oldRecognizedText else { return }
        try Item.filter(Item.Columns.rowID == rowID && Column("isStack") == true).updateAll(
            db, Item.Columns.searchText.set(to: newSearchText),
            Item.Columns.recognizedText.set(to: newRecognizedText))
    }

    static func refreshStacks(_ rowIDs: [Int64], in db: Database) throws {
        for rowID in Set(rowIDs) {
            guard var stack = try Item.fetchOne(db, key: rowID), stack.isStack else { continue }
            let files = try Item.filter(Item.Columns.parentRowID == rowID).order(Item.Columns.rowID).fetchAll(db)
            guard !files.isEmpty else {
                try stack.delete(db)
                continue
            }
            if !stack.isRenamed { stack.title = files.map(\.title).joined(separator: ", ") }
            // SE-02、ST-25：自定义堆名不包含成员名称，索引必须另存每个成员的当前显示名。
            stack.searchText = Self.stackSearchText(of: files)
            // SE-07：成员变化（移出、重新定位）后，堆上汇总的识别文字也跟着变
            stack.recognizedText = Self.stackRecognizedText(of: files)
            // CB-05、ST-13：再次复制剩余成员（包括只剩一个文件）也应命中当前堆，撤销时同步恢复。
            if stack.contentHash != nil {
                let paths = files.compactMap(\.lastKnownPath)
                stack.contentHash = paths.count == files.count ? ContentFingerprint.hash(filePaths: paths) : nil
            }
            stack.byteSize = files.compactMap(\.byteSize).reduce(0, +)
            let kinds = Set(files.map(\.kind))
            stack.kind = kinds.count == 1 ? kinds.first! : .file
            if stack.storage == .reference {
                let states = files.compactMap(\.health)
                stack.health = states.contains(.missing) ? .missing : states.contains(.unavailable) ? .unavailable : .ok
            }
            try stack.update(
                db,
                columns: [
                    "title", "searchText", "recognizedText", "contentHash", "byteSize", "kind", "health",
                ])
        }
    }
}
