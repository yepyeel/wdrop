import Foundation
import Testing

@testable import Core

/// ST-25：重命名只改 wdrop 中的显示名；自动的标题更新不覆盖用户起的名称。
struct RenameTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    @Test func renamingIsSearchableAndCanBeUndone() throws {
        let item = try database.insert(Item(zone: .library, kind: .text, title: "first line", searchText: "first line"))

        try database.rename(item.id, to: "季度总结")
        let renamed = try #require(try database.item(id: item.id))
        #expect(renamed.title == "季度总结" && renamed.isRenamed)
        let found = try database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_fts WHERE item_fts MATCH '\"季度总\"'")
        }
        #expect(found == 1)

        try database.rename(item.id, to: "first line", isRenamed: false)
        #expect(try database.item(id: item.id)?.isRenamed == false)
    }

    @Test func linkTitlesDoNotReplaceTheUsersName() throws {
        let url = "https://example.com/a"
        let item = try database.insert(Item(zone: .clipboard, kind: .link, title: url, searchText: url))
        try database.rename(item.id, to: url)

        try database.saveLinkTitle("Example", for: item.id)

        #expect(try database.item(id: item.id)?.title == url)
    }

    @Test func exportNameKeepsTheOriginalExtension() {
        var item = Item(zone: .library, kind: .pdf, title: "report.pdf")
        item.lastKnownPath = "/Users/me/report.pdf"
        #expect(item.exportName == "report.pdf")

        item.title = "Q4 总结"
        item.isRenamed = true
        #expect(item.exportName == "Q4 总结.pdf")

        item.title = "Q4.PDF"
        #expect(item.exportName == "Q4.PDF")

        // 剪切的文件按原路径的扩展名
        item.lastKnownPath = nil
        item.originalPath = "/Users/me/photo.heic"
        item.title = "海边"
        #expect(item.exportName == "海边.heic")
    }

    // MARK: - 修改内容（ST-26）

    private func insertText() throws -> Item {
        var item = Item(zone: .library, kind: .richText, title: "原来的第一行", searchText: "原来的第一行\n第二行")
        item.contentHash = "old"
        return try database.insert(
            item,
            representations: [
                .init(itemIndex: 0, type: "public.rtf", data: Data("rtf".utf8)),
                .init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("原来的第一行\n第二行".utf8)),
            ])
    }

    private static func source(_ text: String, kind: ItemKind = .text) -> (Item, [Representation.Content]) {
        var source = Item(zone: .library, kind: kind, title: text, searchText: text)
        source.contentHash = "new"
        return (source, [.init(itemIndex: 0, type: "public.utf8-plain-text", data: Data(text.utf8))])
    }

    @Test func replacingContentUpdatesTheFormatsAndTheSearchIndex() throws {
        let item = try insertText()
        let (source, formats) = Self.source("改过的文字")

        try database.replaceContent(of: item.id, with: source, representations: formats)

        let edited = try #require(try database.item(id: item.id))
        #expect(edited.kind == .text && edited.title == "改过的文字" && edited.contentHash == "new")
        #expect(try database.representations(of: edited).map(\.content) == formats)
        let matches = { (query: String) in
            try database.writer.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_fts WHERE item_fts MATCH ?", arguments: [query])
            }
        }
        #expect(try matches("\"改过的\"") == 1)
        #expect(try matches("\"第二行\"") == 0)
    }

    @Test func replacingContentCanBeUndoneWithTheOriginalItem() throws {
        // 和撤销时一样用读回的条目：数据库中的时间精确到毫秒
        let item = try #require(try database.item(id: insertText().id))
        let formats = try database.representations(of: item).map(\.content)
        let (source, edited) = Self.source("改过的文字")
        try database.replaceContent(of: item.id, with: source, representations: edited)

        try database.replaceContent(of: item.id, with: item, representations: formats)

        let restored = try #require(try database.item(id: item.id))
        #expect(restored == item)
        #expect(try database.representations(of: restored).map(\.content) == formats)
    }

    /// 用户起的名称、分类和来源都不受内容变化影响；手动的敏感标记优先（D-36）。
    @Test func replacingContentKeepsWhatTheContentDoesNotDecide() throws {
        var item = try insertText()
        try database.rename(item.id, to: "我的名称")
        try database.setSensitive(false, for: [item.id])
        try database.setCategory("notes", for: [item.id])
        item = try #require(try database.item(id: item.id))
        var (source, formats) = Self.source("sk-secret")
        source.title = item.title
        source.isRenamed = true
        source.isSensitive = true

        try database.replaceContent(of: item.id, with: source, representations: formats)

        let edited = try #require(try database.item(id: item.id))
        #expect(edited.title == "我的名称" && edited.isRenamed)
        #expect(edited.category == "notes" && edited.categorySource == .manual)
        #expect(!edited.isSensitive)
    }

    @Test func editingALinkFetchesItsTitleAgain() throws {
        let url = "https://example.com/a"
        let item = try database.insert(Item(zone: .library, kind: .link, title: url, searchText: url))
        try database.saveLinkTitle("Example", for: item.id)
        #expect(try database.item(id: item.id)?.linkFetchedAt != nil)
        let (source, formats) = Self.source("https://example.com/b", kind: .link)

        try database.replaceContent(of: item.id, with: source, representations: formats)

        let edited = try #require(try database.item(id: item.id))
        #expect(edited.linkFetchedAt == nil && edited.title == "https://example.com/b")
    }

    @Test func replacingTheContentOfAMissingItemFails() {
        let (source, formats) = Self.source("text")

        #expect(throws: (any Error).self) {
            try database.replaceContent(of: UUID(), with: source, representations: formats)
        }
    }
}
