import Foundation
import GRDB
import Testing

@testable import Core

/// 全文索引通过触发器与条目表保持同步（SE-02、SE-05）。
struct FullTextIndexTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    private func titles(matching phrase: String) throws -> [String] {
        try database.writer.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT item.title FROM item_fts JOIN item ON item.rowID = item_fts.rowid
                    WHERE item_fts MATCH ? ORDER BY item.rowID
                    """,
                arguments: ["\"\(phrase)\""])
        }
    }

    /// 外部内容的索引与条目表不一致时，FTS5 的完整性检查会报错。
    private func checkIntegrity() throws {
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('integrity-check', 1)")
        }
    }

    @Test func indexesTitleTextAndSourceAppName() throws {
        try database.insert(
            Item(zone: .clipboard, kind: .text, title: "周报", searchText: "明天下午的会议纪要", sourceAppName: "企业微信"))

        #expect(try titles(matching: "会议纪") == ["周报"])
        #expect(try titles(matching: "企业微") == ["周报"])
        #expect(try titles(matching: "不存在") == [])
        try checkIntegrity()
    }

    @Test func followsUpdatesOfIndexedColumns() throws {
        var item = try database.insert(Item(zone: .clipboard, kind: .text, title: "Invoice 2026-10"))

        item.title = "Receipt 2026-11"
        try database.update(item)

        #expect(try titles(matching: "invoice") == [])
        #expect(try titles(matching: "receipt") == ["Receipt 2026-11"])
        try checkIntegrity()
    }

    /// 更新其他列时，触发器不重建索引，索引仍然正确。
    @Test func staysConsistentWhenOtherColumnsChange() throws {
        var item = try database.insert(Item(zone: .clipboard, kind: .text, title: "下周一出差去上海"))

        item.useCount = 5
        item.zone = .library
        try database.update(item)
        try database.markDeleted([item.id])

        #expect(try titles(matching: "去上海") == ["下周一出差去上海"])
        try checkIntegrity()
    }

    @Test func removesDeletedItems() throws {
        let item = try database.insert(Item(zone: .clipboard, kind: .text, title: "临时的验证码"))
        let other = try database.insert(Item(zone: .clipboard, kind: .text, title: "长期的验证码"))

        try database.deletePermanently([item.id])

        #expect(try titles(matching: "验证码") == [other.title])
        try checkIntegrity()
    }
}
