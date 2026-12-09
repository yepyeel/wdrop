import Foundation
import GRDB

/// 图片文字识别的后台补写（SE-07）。识别出的文字只用于搜索：单独保存在 `recognizedText`，
/// 不写进 `searchText`，不算正文摘录（`Item.excerpt`），所以不会发送给分类服务。全文索引由触发器同步更新。
extension AppDatabase {
    /// 等待识别的条目：没有删除的图片，包括剪贴板中的图片和暂存、库中的图片文件。堆本身没有内容，不算。
    private static let needsRecognition = SQL(
        sql: "recognizedAt IS NULL AND deletedAt IS NULL AND isStack = 0 AND kind = 'image'")

    /// 只覆盖等待识别的少数条目，统计积压数量时不用扫描整个条目表。
    static func createRecognitionBacklogIndex(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE INDEX item_on_pendingRecognition ON item(createdAt)
                WHERE recognizedAt IS NULL AND deletedAt IS NULL AND isStack = 0 AND kind = 'image'
                """)
    }

    /// 最新的在前：刚放进来的图片先能搜到。
    public func itemsNeedingRecognition(limit: Int) throws -> [Item] {
        try writer.read { db in
            try Item.filter(Self.needsRecognition).order(Item.Columns.createdAt.desc).limit(limit).fetchAll(db)
        }
    }

    /// 等待识别的条目数；数据库变化时给出新的值。
    public func observeRecognitionBacklog() -> AsyncValueObservation<Int> {
        ValueObservation.trackingConstantRegion { db in try Item.filter(Self.needsRecognition).fetchCount(db) }
            .removeDuplicates()
            .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    /// 写回识别出的文字，没有文字时只记下识别过。只改这两列，不覆盖同时进行的其他改动；
    /// 条目已被删除或已经识别过时不变。
    public func saveRecognition(
        _ text: String?, for id: Item.ID, recognizedFrom snapshot: Item? = nil, at date: Date = .now
    ) throws {
        try writer.write { db in
            guard
                let item = try Item.filter(Item.Columns.id == id && Item.Columns.recognizedAt == nil).fetchOne(db),
                item.deletedAt == nil
            else { return }
            // 重新定位或引用恢复后，旧任务不能把旧图片的文字（或失败结果）写到新位置上。
            if let snapshot {
                guard item.bookmark == snapshot.bookmark, item.lastKnownPath == snapshot.lastKnownPath,
                    item.blobHash == snapshot.blobHash, item.contentHash == snapshot.contentHash,
                    item.health == snapshot.health
                else { return }
            }
            // SE-07：升级后的补识别可能碰到暂时读不了的图片，不清掉之前仍能用于搜索的文字。
            let updatedText = text ?? item.recognizedText
            try Item.filter(Item.Columns.id == id).updateAll(
                db, Item.Columns.recognizedText.set(to: updatedText),
                Item.Columns.recognizedAt.set(to: date))
            if let parent = item.parentRowID { try Self.refreshStackText(parent, in: db) }
        }
    }

    /// SE-07、ST-05：堆本身不识别，堆中的子条目也不单独显示，所以成员识别出的文字按顺序汇总到堆上，
    /// 搜索时命中整个堆。
    static func stackRecognizedText(of files: [Item]) -> String? {
        let texts = files.compactMap(\.recognizedText)
        return texts.isEmpty ? nil : boundedJoined(texts, limit: stackTextLimit)
    }
}
