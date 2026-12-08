import Foundation
import Testing

@testable import Core

/// ST-53：存储页面的统计：按区域和类型的占用、最大的条目、闲置的暂存。
struct StorageUsageTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    @discardableResult
    private func insertFile(
        _ title: String, zone: Zone, storage: StorageMode = .copy, kind: ItemKind = .pdf, bytes: Int64,
        lastUsed: Date = .now
    ) throws -> Item {
        var item = Item(zone: zone, storage: storage, kind: kind, title: title, createdAt: lastUsed)
        item.byteSize = bytes
        if storage != .reference { item.blobHash = String(repeating: title.first.map(String.init) ?? "a", count: 64) }
        return try database.insert(item)
    }

    @discardableResult
    private func insertClipboard(_ title: String, kind: ItemKind = .image, bytes: Int) throws -> Item {
        try database.insert(
            Item(zone: .clipboard, kind: kind, title: title),
            representations: [.init(itemIndex: 0, type: "public.png", data: Data(count: bytes))])
    }

    private func usage(idleBefore: Date = .distantPast) throws -> StorageUsage {
        try database.storageUsage(idleShelfBefore: idleBefore)
    }

    /// U-07、MW-01：堆只算一次，删除后的库条目才进入「最近删除」计数。
    @Test(.timeLimit(.minutes(1)))
    func sidebarCountsFollowTopLevelItems() async throws {
        func insertStack(in zone: Zone) throws -> Item {
            try database.insert(
                Item(zone: zone, kind: .file, title: "stack"),
                files: ["a", "b"].map { Item(zone: zone, kind: .file, title: $0) })
        }
        let libraryStack = try insertStack(in: .library)
        let clipboardStack = try insertStack(in: .clipboard)
        let shelfStack = try insertStack(in: .shelf)
        try insertFile("library", zone: .library, bytes: 1)
        var counts = database.observeSidebarCounts().makeAsyncIterator()
        #expect(try await counts.next() == SidebarCounts(library: 2, clipboard: 1))

        try database.markDeleted([libraryStack.id, clipboardStack.id, shelfStack.id])
        #expect(try await counts.next() == SidebarCounts(library: 1, recentlyDeleted: 1))

        try database.restore([libraryStack.id, clipboardStack.id])
        #expect(try await counts.next() == SidebarCounts(library: 2, clipboard: 1))
    }

    @Test func countsStoredContentByArea() throws {
        try insertFile("a", zone: .library, bytes: 1_000)
        try insertFile("b", zone: .shelf, bytes: 200)
        try insertClipboard("c", bytes: 30)
        let deleted = try insertFile("d", zone: .library, bytes: 4)
        try database.markDeleted([deleted.id])

        let usage = try usage()
        #expect(usage.areas[.library] == .init(count: 1, bytes: 1_000))
        #expect(usage.areas[.shelf] == .init(count: 1, bytes: 200))
        #expect(usage.areas[.clipboard] == .init(count: 1, bytes: 30))
        #expect(usage.areas[.recentlyDeleted] == .init(count: 1, bytes: 4))
        #expect(usage.totalBytes == 1_234)
    }

    @Test func referencesUseNoSpace() throws {
        try insertFile("movie", zone: .shelf, storage: .reference, kind: .video, bytes: 5_000_000_000)

        let usage = try usage()
        #expect(usage.areas[.shelf] == .init(count: 1, bytes: 0))
        #expect(usage.kinds[.video] == nil)
        #expect(usage.largest.isEmpty)
    }

    @Test func stacksCountTheirStoredFiles() throws {
        var first = Item(zone: .library, kind: .image, title: "a")
        first.blobHash = String(repeating: "a", count: 64)
        first.byteSize = 10
        var second = Item(zone: .library, storage: .reference, kind: .image, title: "b")
        second.byteSize = 99
        var stack = Item(zone: .library, kind: .image, title: "a, b")
        stack.byteSize = 109
        try database.insert(stack, files: [first, second])

        #expect(try usage().areas[.library] == .init(count: 1, bytes: 10))
    }

    @Test func groupsByKindAndListsTheLargestItems() throws {
        try insertFile("small", zone: .library, kind: .pdf, bytes: 10)
        try insertFile("big", zone: .library, kind: .video, bytes: 900)
        try insertClipboard("shot", bytes: 50)

        let usage = try usage()
        #expect(usage.kinds[.pdf] == .init(count: 1, bytes: 10))
        #expect(usage.kinds[.video] == .init(count: 1, bytes: 900))
        #expect(usage.kinds[.image] == .init(count: 1, bytes: 50))
        #expect(usage.largest.map(\.item.title) == ["big", "shot", "small"])
        #expect(usage.largest.map(\.size) == [900, 50, 10])
    }

    @Test func suggestsIdleShelfItemsThatUseSpace() throws {
        let old = Date.now.addingTimeInterval(-3 * 86_400)
        let idle = try insertFile("idle", zone: .shelf, bytes: 70, lastUsed: old)
        try insertFile("idle reference", zone: .shelf, storage: .reference, bytes: 70, lastUsed: old)
        try insertFile("recent", zone: .shelf, bytes: 70)

        let usage = try usage(idleBefore: .now.addingTimeInterval(-86_400))
        #expect(usage.idleShelf == .init(count: 1, bytes: 70))
        #expect(usage.idleShelfIDs == [idle.id])
    }

    @Test func skipsItemsWaitingToBeUndone() throws {
        let item = try insertClipboard("deleted", bytes: 100)
        try database.markDeleted([item.id])

        #expect(try usage().areas[.clipboard] == nil)
    }
}
