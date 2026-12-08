import Foundation
import GRDB
import Testing

@testable import Core

/// 条目的增删改查（PRD-00 §8）。
struct ItemTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    /// 数据库中的时间精确到毫秒，测试用整秒，读回后可以直接比较。
    private static func date(_ minutes: Int) -> Date {
        Date(timeIntervalSince1970: 1_793_000_000 + Double(minutes) * 60)
    }

    @discardableResult
    private func insert(
        _ title: String, zone: Zone = .clipboard, kind: ItemKind = .text, minutes: Int = 0, parent: Item? = nil
    ) throws -> Item {
        var item = Item(zone: zone, kind: kind, title: title, searchText: title, createdAt: Self.date(minutes))
        item.parentRowID = parent?.rowID
        return try database.insert(item)
    }

    @Test func insertAssignsRowIDAndKeepsEveryField() throws {
        var item = Item(
            zone: .library, storage: .moved, kind: .pdf, title: "身份证扫描件.pdf", searchText: "姓名 出生",
            sourceApp: "com.apple.finder", sourceAppName: "访达", sourceURL: URL(string: "https://example.com/a"),
            createdAt: Self.date(0))
        item.category = "id_document"
        item.categorySource = .jev
        item.categoryConfidence = 0.92
        item.categoryModel = "jev-1"
        item.bookmark = Data([1, 2, 3])
        item.lastKnownPath = "/Users/me/Desktop/身份证扫描件.pdf"
        item.blobHash = String(repeating: "ab", count: 32)
        item.byteSize = 1_234_567
        item.originalPath = "/Users/me/Desktop/身份证扫描件.pdf"
        item.health = .relocated
        item.isSensitive = true
        item.sensitivityOverride = true
        item.lastUsedAt = Self.date(5)
        item.useCount = 3
        item.expiresAt = Self.date(60)
        item.syncVersion = 2

        let inserted = try database.insert(item)

        #expect(item.rowID == nil)
        #expect(inserted.rowID != nil)
        item.rowID = inserted.rowID
        #expect(try database.item(id: item.id) == item)
    }

    @Test func visibleItemsAreNewestFirstAndOnlyInTheirZone() throws {
        try insert("早", minutes: 0)
        try insert("晚", minutes: 2)
        try insert("中", minutes: 1)
        try insert("暂存", zone: .shelf, minutes: 3)

        #expect(try database.items(in: .clipboard).map(\.title) == ["晚", "中", "早"])
        #expect(try database.items(in: .shelf).map(\.title) == ["暂存"])
        #expect(try database.items(in: .library).isEmpty)
    }

    @Test func sameTimeKeepsInsertionOrder() throws {
        try insert("先", minutes: 0)
        try insert("后", minutes: 0)

        #expect(try database.items(in: .clipboard).map(\.title) == ["后", "先"])
    }

    @Test func updateSavesChanges() throws {
        var item = try insert("旧标题")
        item.title = "新标题"
        item.zone = .library
        item.useCount = 1
        item.lastUsedAt = Self.date(10)

        try database.update(item)

        #expect(try database.item(id: item.id) == item)
        #expect(try database.items(in: .clipboard).isEmpty)
    }

    @Test func recentlyDeletedCanBeRestored() throws {
        let kept = try insert("保留", zone: .library, minutes: 0)
        let first = try insert("先删", zone: .library, minutes: 1)
        let second = try insert("后删", zone: .library, minutes: 2)

        try database.markDeleted([first.id], at: Self.date(10))
        try database.markDeleted([second.id], at: Self.date(20))

        #expect(try database.items(in: .library).map(\.id) == [kept.id])
        #expect(try database.recentlyDeletedItems().map(\.id) == [second.id, first.id])
        #expect(try database.item(id: first.id)?.deletedAt == Self.date(10))

        #expect(try database.restore([first.id, second.id]) == 2)
        #expect(try database.recentlyDeletedItems().isEmpty)
        #expect(try database.items(in: .library).map(\.id) == [second.id, first.id, kept.id])
    }

    @Test func deletePermanentlyRemovesItems() throws {
        let item = try insert("删除")
        let other = try insert("留下")

        #expect(try database.deletePermanently([item.id]) == 1)

        #expect(try database.item(id: item.id) == nil)
        #expect(try database.items(in: .clipboard).map(\.id) == [other.id])
    }

    /// ST-05：堆只显示一张卡片；移到最近删除、恢复、彻底删除时，子条目跟着堆一起处理。
    @Test func stackChildrenFollowTheirParent() throws {
        let stack = try insert("3 个文件", zone: .library, kind: .file, minutes: 0)
        let children = try (1...3).map { try insert("文件 \($0)", zone: .library, kind: .file, parent: stack) }

        #expect(try database.items(in: .library).map(\.id) == [stack.id])

        try database.markDeleted([stack.id], at: Self.date(10))
        for child in children {
            #expect(try database.item(id: child.id)?.deletedAt == Self.date(10))
        }
        #expect(try database.recentlyDeletedItems().map(\.id) == [stack.id])

        try database.restore([stack.id])
        #expect(try database.item(id: children[0].id)?.deletedAt == nil)

        try database.deletePermanently([stack.id])
        for child in children {
            #expect(try database.item(id: child.id) == nil)
        }
    }

    @Test func idIsUnique() throws {
        let item = try insert("一")
        var duplicate = Item(zone: .clipboard, kind: .text, title: "二")
        duplicate.id = item.id

        #expect(throws: DatabaseError.self) {
            try database.insert(duplicate)
        }
    }

    /// ST-26、CB-36：剪贴板和库中的文字、链接和颜色能改内容。
    @Test(arguments: [Zone.clipboard, .library], [ItemKind.text, .richText, .link, .color])
    func textIsEditable(zone: Zone, kind: ItemKind) {
        var item = Item(zone: zone, kind: kind, title: "a")
        #expect(item.isContentEditable)

        item.deletedAt = .now
        #expect(!item.isContentEditable)
        item.deletedAt = nil
        // CB-06：只保存了开头，改了会丢掉后面的部分
        item.isPreviewOnly = true
        #expect(!item.isContentEditable)
    }

    @Test func shelfContentIsNotEditable() {
        #expect(!Item(zone: .shelf, kind: .text, title: "a").isContentEditable)
    }

    @Test(arguments: [Zone.clipboard, .library])
    func filesAndImagesAreNotEditable(zone: Zone) {
        #expect(!Item(zone: zone, kind: .image, title: "a").isContentEditable)
        #expect(!Item(zone: zone, storage: .reference, kind: .text, title: "a.txt").isContentEditable)
        var copied = Item(zone: zone, kind: .text, title: "a.txt")
        copied.blobHash = "hash"
        #expect(!copied.isContentEditable)
    }
}
