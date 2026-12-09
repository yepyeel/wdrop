import Foundation
import GRDB

/// 正文摘录的后台补写（SE-02、PRD-03 §5.2）。文件类条目的 `searchText` 第一行是文件路径，
/// 摘录接在后面；全文索引由触发器同步更新。
extension AppDatabase {
    /// 等待提取的条目：没有删除的文件（引用或内容库中的文件）。堆本身没有内容，不算。
    private static let needsExtraction = SQL(
        sql:
            "extractedAt IS NULL AND deletedAt IS NULL AND isStack = 0 AND (blobHash IS NOT NULL OR bookmark IS NOT NULL)"
    )

    /// 最新的在前：刚放进来的文件先能搜到。
    public func itemsNeedingExtraction(limit: Int) throws -> [Item] {
        try writer.read { db in
            try Item.filter(Self.needsExtraction).order(Item.Columns.createdAt.desc).limit(limit).fetchAll(db)
        }
    }

    /// 等待提取的条目数；数据库变化时给出新的值。
    public func observeExtractionBacklog() -> AsyncValueObservation<Int> {
        ValueObservation.trackingConstantRegion { db in try Item.filter(Self.needsExtraction).fetchCount(db) }
            .removeDuplicates()
            .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    /// 写回摘录，没有可提取的文字时只记下提取过。只改这两列，不覆盖同时进行的存储方式转换等改动；
    /// 条目已被删除或已经提取过时不变。
    public func saveExtraction(
        _ text: String?, for id: Item.ID, extractedFrom snapshot: Item? = nil, at date: Date = .now
    ) throws {
        try writer.write { db in
            guard
                let item = try Item.filter(Item.Columns.id == id && Item.Columns.extractedAt == nil).fetchOne(db)
            else { return }
            guard item.deletedAt == nil else { return }
            // SE-02：重新定位或引用恢复后，旧任务不能把旧内容（或失败结果）写到新位置上。
            if let snapshot {
                guard item.bookmark == snapshot.bookmark, item.lastKnownPath == snapshot.lastKnownPath,
                    item.blobHash == snapshot.blobHash, item.title == snapshot.title, item.health == snapshot.health
                else { return }
            }
            let path = item.searchText.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            let searchText = [path, text ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
            try Item.filter(Item.Columns.id == id).updateAll(
                db, Item.Columns.searchText.set(to: searchText), Item.Columns.extractedAt.set(to: date))
            // ST-05：堆中的子条目不单独显示，摘录汇总到堆上，按正文能找到整个堆
            if let parent = item.parentRowID { try Self.refreshStackText(parent, in: db) }
        }
    }
}

extension Item {
    /// 正文摘录（PRD-03 §5.2）：文件类条目是 `searchText` 第一行（文件路径）之后的部分，其他条目是文字本身。
    public var excerpt: String? {
        guard isFile else { return searchText.isEmpty ? nil : searchText }
        let parts = searchText.split(separator: "\n", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : nil
    }
}
