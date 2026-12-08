import Core
import Foundation
import GRDB
import Testing

@testable import Search

/// MW-01、CB-35：管理窗口的行：集合中的条目、排序、截短的全文和大小。
struct ItemRowsTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    @discardableResult
    private func insert(
        _ title: String, kind: ItemKind = .text, zone: Zone = .library, bytes: Int64? = nil,
        category: String? = nil, app: String? = nil, daysAgo: Double = 0
    ) throws -> Item {
        var item = Item(
            zone: zone, kind: kind, title: title, searchText: title, sourceApp: app, sourceAppName: app,
            createdAt: .now.addingTimeInterval(-daysAgo * 86_400))
        item.byteSize = bytes
        item.category = category
        return try database.insert(item)
    }

    private func rows(
        _ query: String = "", in scope: ItemSearch.Scope = .zone(.library), sort: ItemSearch.Sort? = nil,
        limit: Int = 50
    ) throws -> [ItemRow] {
        try database.writer.read { db in
            try ItemSearch(query: query, in: scope, sort: sort, limit: limit).fetchRows(db)
        }
    }

    private func titles(
        _ query: String = "", in scope: ItemSearch.Scope = .zone(.library), sort: ItemSearch.Sort? = nil
    ) throws -> [String] {
        try rows(query, in: scope, sort: sort).map(\.item.title)
    }

    @Test func collectionScopeShowsOnlyItsLibraryItems() throws {
        let work = try database.createCollection(named: "Work")
        let report = try insert("report")
        let deleted = try insert("deleted report")
        try insert("other")
        try database.addItems([report.id, deleted.id], to: work.id)
        try database.markDeleted([deleted.id])

        #expect(try titles(in: .collection(work.id)) == ["report"])
        // 搜索和筛选在集合中同样可用
        #expect(try titles("rep", in: .collection(work.id)) == ["report"])
        #expect(try titles("other", in: .collection(work.id)).isEmpty)
    }

    @Test func sortsByTheChosenColumn() throws {
        try insert("banana", kind: .pdf, bytes: 20, category: "travel", app: "Safari", daysAgo: 1)
        try insert("Apple", kind: .image, bytes: 300, app: "Notes", daysAgo: 2)
        try insert("cherry", kind: .text, bytes: 1, category: "invoice_receipt")

        #expect(try titles(sort: .init(.title, ascending: true)) == ["Apple", "banana", "cherry"])
        #expect(try titles(sort: .init(.size, ascending: false)) == ["Apple", "banana", "cherry"])
        #expect(try titles(sort: .init(.date, ascending: true)) == ["Apple", "banana", "cherry"])
        // 类型按 ItemKind 的顺序：图片、PDF……文本
        #expect(try titles(sort: .init(.kind, ascending: true)) == ["Apple", "banana", "cherry"])
        // 没有分类的排在最后
        #expect(try titles(sort: .init(.category, ascending: true)) == ["cherry", "banana", "Apple"])
        #expect(try titles(sort: .init(.category, ascending: false)) == ["banana", "cherry", "Apple"])
        #expect(try titles(sort: .init(.source, ascending: true)) == ["Apple", "banana", "cherry"])
    }

    @Test func sortOverridesRelevance() throws {
        try insert("invoice zebra")
        try insert("invoice apple", daysAgo: 1)

        #expect(try titles("invoice", sort: .init(.title, ascending: true)) == ["invoice apple", "invoice zebra"])
    }

    @Test func recentlyDeletedSortsByTheDeletionDate() throws {
        let first = try insert("deleted first")
        let second = try insert("deleted second", daysAgo: 3)
        try database.markDeleted([first.id], at: .now.addingTimeInterval(-60))
        try database.markDeleted([second.id])

        #expect(
            try titles(in: .recentlyDeleted, sort: .init(.date, ascending: false)) == [
                "deleted second", "deleted first",
            ])
    }

    @Test func truncatesTheFullTextAndKeepsTheRest() throws {
        let long = String(repeating: "长", count: ItemRow.textLength * 3)
        var item = Item(zone: .clipboard, kind: .text, title: "long", searchText: long)
        item.category = "other"
        item = try database.insert(item)

        let row = try #require(try rows(in: .zone(.clipboard)).first)
        #expect(row.item.searchText.count == ItemRow.textLength)
        #expect(row.isTextTruncated)
        #expect(row.item.title == "long")
        #expect(row.item.category == "other")
        #expect(row.item.rowID == item.rowID)
    }

    @Test func sizeIsTheFileSizeOrTheSavedFormats() throws {
        try insert("file", kind: .pdf, bytes: 1_234)
        try database.insert(
            Item(zone: .library, kind: .image, title: "image"),
            representations: [
                .init(itemIndex: 0, type: "public.png", data: Data(count: 100)),
                .init(itemIndex: 0, type: "public.tiff", data: Data(count: 50)),
            ])
        try insert("empty")

        let sizes = Dictionary(uniqueKeysWithValues: try rows().map { ($0.item.title, $0.size) })
        #expect(sizes == ["file": 1_234, "image": 150, "empty": 0])
    }

    @Test func rawRowsNeverContainTheUnabridgedText() throws {
        let long = String(repeating: "长", count: 100_000)
        try database.insert(Item(zone: .clipboard, kind: .text, title: "long", searchText: long))

        try database.writer.read { db in
            // 同时覆盖管理窗口和存储页面共用的投影，检查解码前的全部列。
            for size in [ItemRow.displaySize, ItemRow.storedSize] {
                let row = try #require(
                    try Row.fetchOne(db, sql: "SELECT \(ItemRow.selection(in: db, size: size)) FROM item"))
                #expect(row.columnNames.filter { $0 == "searchText" }.count == 1)
                #expect(row.count == (try db.columns(in: "item").count) + 1)
                for (column, value) in row where column == "searchText" {
                    #expect(String.fromDatabaseValue(value)?.count == ItemRow.textLength + 1)
                }
            }
        }
    }

    @Test func emojiCardKeepsWholeCharactersAndCountsTheCurrentFullText() async throws {
        let family = "👨‍👩‍👧‍👦"
        let item = try database.insert(
            Item(zone: .clipboard, kind: .text, title: "Families", searchText: String(repeating: family, count: 200)))
        let search = ItemSearch(query: "", in: .zone(.clipboard), limit: 1)
        var cards = database.observeCardRows(search).makeAsyncIterator()
        let row = try #require(try await cards.next()?.first)

        // 第 1,000 个标量落在第 143 个家庭 emoji 中间，预览只能留下前 142 个完整字符。
        #expect(row.isTextTruncated)
        #expect(row.item.searchText == String(repeating: family, count: 142))
        var counts = database.observeSearchTextCharacterCount(of: row.item).makeAsyncIterator()
        let originalCount = try await counts.next()
        #expect(originalCount == .some(200))

        // 只改预览之后的正文，预览前缀和全文标量数都不变，但卡片字数需要刷新。
        var edited = item
        edited.searchText = String(repeating: family, count: 143) + String(repeating: "字", count: 399)
        try database.update(edited)
        let editedCount = try await counts.next()
        #expect(editedCount == .some(542))
    }

    @Test func countsAllResultsBeyondTheLimit() async throws {
        for index in 0..<5 { try insert("item \(index)") }

        let search = ItemSearch(query: "", in: .zone(.library), limit: 2)
        var iterator = database.observeRows(search).makeAsyncIterator()
        let result = try #require(try await iterator.next())
        #expect(result.rows.count == 2)
        #expect(result.totalCount == 5)
    }
}
