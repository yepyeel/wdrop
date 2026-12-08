import GRDB
import Testing

/// SE-05：系统自带的 SQLite 支持 FTS5 trigram 分词，以及它在中文搜索中的限制。
struct TrigramTests {
    private func makeDatabase() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE VIRTUAL TABLE doc USING fts5(body, tokenize='trigram')")
            for body in ["今天的会议纪要已经发出", "Invoice 2026-10 已付款", "下周一出差去上海"] {
                try db.execute(sql: "INSERT INTO doc(body) VALUES (?)", arguments: [body])
            }
        }
        return queue
    }

    private func count(_ queue: DatabaseQueue, matching phrase: String) throws -> Int {
        try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM doc WHERE doc MATCH ?", arguments: ["\"\(phrase)\""])!
        }
    }

    @Test func matchesSubstringsOfThreeOrMoreCharacters() throws {
        let queue = try makeDatabase()
        #expect(try count(queue, matching: "会议纪") == 1)
        #expect(try count(queue, matching: "去上海") == 1)
        // 默认不区分大小写
        #expect(try count(queue, matching: "invoice") == 1)
    }

    /// 少于 3 个字的搜索词用全文索引搜不到，所以 1–2 个字改用子串匹配（SE-05）。
    @Test func needsSubstringFallbackForShortTerms() throws {
        let queue = try makeDatabase()
        #expect(try count(queue, matching: "会议") == 0)
        let fallback = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM doc WHERE body LIKE ?", arguments: ["%会议%"])!
        }
        #expect(fallback == 1)
    }
}
