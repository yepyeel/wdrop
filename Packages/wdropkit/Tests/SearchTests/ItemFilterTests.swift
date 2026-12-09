import Core
import Foundation
import Testing

@testable import Search

/// SE-03：按类型、存储方式、来源 App、分类、时间筛选，以及筛选菜单中的选项。
struct ItemFilterTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    @discardableResult
    private func insert(
        _ title: String, kind: ItemKind = .text, zone: Zone = .clipboard, storage: StorageMode = .copy,
        blobHash: String? = nil, app: String? = nil, category: String? = nil, daysAgo: Double = 0
    ) throws -> Item {
        var item = Item(
            zone: zone, storage: storage, kind: kind, title: title, searchText: title, sourceApp: app,
            sourceAppName: app.map { "App \($0)" }, createdAt: .now.addingTimeInterval(-daysAgo * 86_400))
        item.blobHash = blobHash
        item.category = category
        return try database.insert(item)
    }

    private func titles(
        _ query: String = "", filter: ItemFilter, in scope: ItemSearch.Scope = .zone(.clipboard)
    ) throws -> [String] {
        try database.items(matching: ItemSearch(query: query, in: scope, filter: filter, limit: 50)).map(\.title)
    }

    @Test func emptyFilterIsNotASearch() {
        #expect(ItemSearch(query: " ", in: .zone(.clipboard), limit: 10).isEmpty)
        #expect(!ItemSearch(query: "", in: .zone(.clipboard), filter: ItemFilter(kind: .link), limit: 10).isEmpty)
    }

    @Test func filtersByKindNewestFirst() throws {
        try insert("old link", kind: .link, daysAgo: 2)
        try insert("text")
        try insert("new link", kind: .link)

        #expect(try titles(filter: ItemFilter(kind: .link)) == ["new link", "old link"])
    }

    @Test func filtersBySourceAppAndTime() throws {
        try insert("wechat today", app: "wechat")
        try insert("wechat last month", app: "wechat", daysAgo: 20)
        try insert("safari today", app: "safari")

        #expect(try titles(filter: ItemFilter(sourceApp: "wechat")) == ["wechat today", "wechat last month"])
        let week = Date.now.addingTimeInterval(-7 * 86_400)
        #expect(try titles(filter: ItemFilter(sourceApp: "wechat", since: week)) == ["wechat today"])
    }

    @Test func filtersCombineWithTheQuery() throws {
        try insert("invoice link", kind: .link)
        try insert("invoice text")
        try insert("other link", kind: .link)

        #expect(try titles("invoice", filter: ItemFilter(kind: .link)) == ["invoice link"])
        // 1–2 个字的短词也能和筛选一起用
        #expect(try titles("vo", filter: ItemFilter(kind: .link)) == ["invoice link"])
    }

    /// 存储方式只用于文件类条目：钉住到库的文字也是副本，但不算在「副本」里（SH-22）。
    @Test func storageAppliesOnlyToFiles() throws {
        try insert("pinned text", zone: .library)
        try insert("copied file", kind: .pdf, zone: .library, blobHash: "abc")
        try insert("referenced file", kind: .pdf, zone: .library, storage: .reference)

        let scope = ItemSearch.Scope.zone(.library)
        #expect(try titles(filter: ItemFilter(storage: .copy), in: scope) == ["copied file"])
        #expect(try titles(filter: ItemFilter(storage: .reference), in: scope) == ["referenced file"])

        let facets = try database.facets(of: ItemSearch(query: "", in: scope, limit: 50))
        #expect(facets.storages.map(\.value).sorted { $0.rawValue < $1.rawValue } == [.copy, .reference])
        #expect(facets.storages.allSatisfy { $0.count == 1 })
    }

    @Test func facetsCountWhatIsPresent() throws {
        try insert("a", app: "wechat")
        try insert("b", app: "wechat")
        try insert("c", kind: .link, app: "safari", category: "article_link")
        try insert("d", kind: .image)

        let facets = try database.facets(of: ItemSearch(query: "", in: .zone(.clipboard), limit: 50))

        #expect(facets.kinds.map(\.value) == [.text, .image, .link])
        #expect(facets.kinds.map(\.count) == [2, 1, 1])
        #expect(facets.sourceApps.map(\.bundleID) == ["wechat", "safari"])
        #expect(facets.sourceApps.first?.name == "App wechat")
        #expect(facets.categories.map(\.value) == ["article_link"])
    }

    /// ST-05、SE-03：混合堆包含哪些类型就出现在哪些筛选里，同一个堆只计数一次。
    @Test func mixedStacksMatchChildKindsWithoutDuplicatingCounts() throws {
        let parent = Item(
            zone: .library, storage: .reference, kind: .file, title: "Mixed stack", searchText: "Mixed stack",
            sourceApp: "finder", sourceAppName: "Finder")
        let children = [ItemKind.document, .document, .code].map {
            Item(zone: .library, storage: .reference, kind: $0, title: "child")
        }
        let stack = try database.insert(parent, files: children)
        let scope = ItemSearch.Scope.zone(.library)

        for kind in [ItemKind.document, .code] {
            #expect(try titles(filter: ItemFilter(kind: kind), in: scope) == ["Mixed stack"])
        }
        #expect(try titles(filter: ItemFilter(kind: .file), in: scope).isEmpty)
        #expect(try titles("Mixed", filter: ItemFilter(kind: .code), in: scope) == ["Mixed stack"])

        let facets = try database.facets(of: ItemSearch(query: "", in: scope, limit: 50))
        #expect(Set(facets.kinds.map(\.value)) == [.document, .code])
        #expect(facets.kinds.allSatisfy { $0.count == 1 })
        #expect(facets.storages.map(\.count) == [1])
        #expect(facets.sourceApps.map(\.count) == [1])

        let selected = try database.facets(
            of: ItemSearch(query: "", in: scope, filter: ItemFilter(kind: .code), limit: 50))
        #expect(Set(selected.kinds.map(\.value)) == [.document, .code])
        #expect(selected.storages.map(\.count) == [1])
        #expect(selected.sourceApps.map(\.count) == [1])

        try database.markDeleted([stack.id])
        #expect(try titles(filter: ItemFilter(kind: .code), in: scope).isEmpty)
        #expect(try titles(filter: ItemFilter(kind: .code), in: .recentlyDeleted) == ["Mixed stack"])
        let deleted = try database.facets(of: ItemSearch(query: "", in: .recentlyDeleted, limit: 50))
        #expect(Set(deleted.kinds.map(\.value)) == [.document, .code])
    }

    /// 某一项的选项不受它自己的选择影响，只受其他筛选条件影响。
    @Test func facetsIgnoreTheirOwnSelection() throws {
        try insert("a", app: "wechat")
        try insert("b", kind: .link, app: "wechat")
        try insert("c", kind: .link, app: "safari")

        let filtered = ItemSearch(query: "", in: .zone(.clipboard), filter: ItemFilter(kind: .link), limit: 50)
        let facets = try database.facets(of: filtered)

        #expect(Set(facets.kinds.map(\.value)) == [.text, .link])
        #expect(facets.sourceApps.map(\.bundleID).sorted() == ["safari", "wechat"])
        #expect(facets.sourceApps.allSatisfy { $0.count == 1 })
    }

    /// SE-02、SE-03：堆内自动分类参与筛选和分类名搜索，组合条件由同一个文件满足。
    @Test func stackCategoriesMatchTheSameChildAsTheKind() throws {
        let parent = Item(zone: .library, storage: .reference, kind: .file, title: "Mixed stack", sourceApp: "finder")
        let children = [ItemKind.document, .code, .code].map {
            Item(zone: .library, storage: .reference, kind: $0, title: "child")
        }
        let stack = try database.insert(parent, files: children)
        for child in try database.files(in: stack) {
            try database.saveClassification(
                category: child.kind == .document ? "meeting_notes" : "source_code", confidence: 0.9,
                model: "test-model", suggestion: nil, for: child.id)
        }
        let scope = ItemSearch.Scope.zone(.library)
        #expect(try titles(filter: ItemFilter(category: "source_code"), in: scope) == ["Mixed stack"])
        #expect(try titles(filter: ItemFilter(kind: .code, category: "source_code"), in: scope) == ["Mixed stack"])
        #expect(try titles(filter: ItemFilter(kind: .document, category: "source_code"), in: scope).isEmpty)
        let facets = try database.facets(of: ItemSearch(query: "", in: scope, limit: 50))
        #expect(Set(facets.categories.map(\.value)) == ["meeting_notes", "source_code"])
        #expect(facets.categories.allSatisfy { $0.count == 1 })
        #expect(facets.storages.map(\.count) == [1])

        let selected = try database.facets(
            of: ItemSearch(
                query: "", in: scope, filter: ItemFilter(kind: .document, category: "source_code"), limit: 50))
        #expect(selected.kinds.map(\.value) == [.code])
        #expect(selected.categories.map(\.value) == ["meeting_notes"])
        #expect(selected.storages.isEmpty)
        #expect(selected.sourceApps.isEmpty)

        for query in ["代码", "code"] {
            let search = ItemSearch(query: query, in: scope, limit: 50, categoryKeys: { _ in ["source_code"] })
            #expect(try database.items(matching: search).map(\.id) == [stack.id])
            #expect(try database.facets(of: search).categories.allSatisfy { $0.count == 1 })
        }

        try database.markDeleted([stack.id])
        #expect(try titles(filter: ItemFilter(category: "source_code"), in: scope).isEmpty)
        #expect(try titles(filter: ItemFilter(category: "source_code"), in: .recentlyDeleted) == ["Mixed stack"])
        let deleted = try database.facets(of: ItemSearch(query: "", in: .recentlyDeleted, limit: 50))
        #expect(Set(deleted.categories.map(\.value)) == ["meeting_notes", "source_code"])
    }

    /// SE-02：搜索分类名（中英文）也能找到条目；文字中含有这个词的条目同样算匹配。
    @Test func categoryNamesAreSearchable() throws {
        try insert("Q4 账单", category: "invoice_receipt")
        try insert("关于发票的说明")
        try insert("other text", category: "meeting_notes")
        let names = ["invoice_receipt": ["发票票据", "Invoices & Receipts"], "meeting_notes": ["会议纪要", "Meeting Notes"]]
        func keys(_ term: String) -> [String] {
            names.filter { $0.value.contains { $0.localizedCaseInsensitiveContains(term) } }.map(\.key)
        }

        func search(_ query: String) throws -> [String] {
            try database.items(
                matching: ItemSearch(query: query, in: .zone(.clipboard), limit: 50, categoryKeys: keys)
            ).map(\.title).sorted()
        }

        #expect(try search("发票") == ["Q4 账单", "关于发票的说明"])
        #expect(try search("invoices") == ["Q4 账单"])
        #expect(try search("meeting") == ["other text"])
        // 多个词仍然都要匹配
        #expect(try search("发票 Q4") == ["Q4 账单"])
    }

    @Test func facetsFollowTheQueryAndScope() throws {
        try insert("meeting notes")
        try insert("meeting link", kind: .link)
        try insert("other", kind: .image)
        try insert("meeting in library", kind: .pdf, zone: .library, blobHash: "x")

        let facets = try database.facets(of: ItemSearch(query: "meeting", in: .zone(.clipboard), limit: 50))
        #expect(Set(facets.kinds.map(\.value)) == [.text, .link])
    }

    /// MW-01：`categoryCounts(in:)` 在普通条目、多分类堆、重复分类成员、软删除成员与空堆回退下必须与 `facets` 严格等价。
    @Test func categoryCountsMatchesFacetsAcrossStacksAndDeletedMembers() throws {
        func expectExactParity() throws {
            let expected = try database.facets(of: ItemSearch(query: "", in: .zone(.library), limit: 1)).categories
            let actual = try database.categoryCounts(in: .library)
            #expect(actual == expected)
        }

        // 1. 普通条目与其他区域、未分类条目
        try insert("Solo Code", zone: .library, category: "source_code")
        try insert("Solo Note", zone: .library, category: "meeting_notes")
        try insert("Uncategorized", zone: .library, category: nil)
        try insert("Clipboard Code", zone: .clipboard, category: "source_code")
        try expectExactParity()

        // 2. 包含重复分类成员与不同分类成员的堆（每个分类对同一堆只计 1 次）
        var stack = Item(zone: .library, storage: .copy, kind: .file, title: "Project Stack")
        stack.category = "other"
        var f1 = Item(zone: .library, storage: .copy, kind: .code, title: "A.swift")
        f1.category = "source_code"
        var f2 = Item(zone: .library, storage: .copy, kind: .code, title: "B.swift")
        f2.category = "source_code"
        var f3 = Item(zone: .library, storage: .copy, kind: .document, title: "Notes.md")
        f3.category = "meeting_notes"
        let savedStack = try database.insert(stack, files: [f1, f2, f3])
        try expectExactParity()

        // 3. 软删除部分成员与全部成员（全部成员软删除后无活跃子成员，回退到父堆的 category）
        let children = try database.files(in: savedStack)
        try database.markDeleted([children[2].id])
        try expectExactParity()

        try database.markDeleted([children[0].id, children[1].id])
        try expectExactParity()

        // 4. 整堆移入最近删除后不再计入库分类
        try database.markDeleted([savedStack.id])
        try expectExactParity()
    }
}
