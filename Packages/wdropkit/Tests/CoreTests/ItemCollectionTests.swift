import Foundation
import GRDB
import Testing

@testable import Core

/// ST-24：集合的新建、重命名、删除，以及条目的加入和移出。
struct ItemCollectionTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    private func insert(_ title: String, zone: Zone = .library) throws -> Item {
        try database.insert(Item(zone: zone, kind: .text, title: title))
    }

    private func memberships() async throws -> [Int64: ItemCollection.ID] {
        var iterator = database.observeCollectionMemberships().makeAsyncIterator()
        return try await iterator.next() ?? [:]
    }

    private func counts() async throws -> [String: Int] {
        var iterator = database.observeCollections().makeAsyncIterator()
        let summaries = try await iterator.next() ?? []
        return Dictionary(uniqueKeysWithValues: summaries.map { ($0.collection.name, $0.itemCount) })
    }

    @Test func createsRenamesAndSortsByName() throws {
        let work = try database.createCollection(named: "Work")
        try database.createCollection(named: "Archive")
        try database.updateCollection(work.id, name: "Projects", color: .teal)

        #expect(try database.collections().map(\.name) == ["Archive", "Projects"])
        #expect(try database.collections().last?.color == .teal)
    }

    /// D-87：新集合自动取用得最少的颜色，用户选的颜色优先；颜色用完后从头再来。
    @Test func newCollectionsPickTheLeastUsedColor() throws {
        let order = CollectionColor.automaticOrder
        #expect(Set(order) == Set(CollectionColor.allCases))
        #expect(try database.nextCollectionColor() == order[0])

        #expect(try database.createCollection(named: "First").color == order[0])
        #expect(try database.createCollection(named: "Chosen", color: order[2]).color == order[2])
        // order[1] 还没用过，order[2] 已经被用户选走
        #expect(try database.createCollection(named: "Next").color == order[1])
        #expect(try database.createCollection(named: "Then").color == order[3])

        for index in order.indices.dropFirst(4) {
            try database.createCollection(named: "Fill \(index)")
        }
        #expect(try database.nextCollectionColor() == order[0])
    }

    /// v13 之前已有的集合依次分配不同的颜色，条目和成员关系不变。
    @Test func migrationGivesExistingCollectionsDifferentColors() throws {
        let queue = try DatabaseQueue()
        var migrator = AppDatabase.migrator
        migrator.eraseDatabaseOnSchemaChange = false
        try migrator.migrate(queue, upTo: "v12")
        let earlier = Date(timeIntervalSince1970: 1)
        let later = Date(timeIntervalSince1970: 2)
        try queue.write { db in
            for (name, date) in [("Later", later), ("Earlier", earlier)] {
                try db.execute(
                    sql: "INSERT INTO itemCollection (id, name, createdAt, lastUsedAt) VALUES (?, ?, ?, ?)",
                    arguments: [UUID(), name, date, date])
            }
        }

        let database = try AppDatabase(queue)

        let colors = Dictionary(uniqueKeysWithValues: try database.collections().map { ($0.name, $0.color) })
        #expect(colors == ["Earlier": .blue, "Later": .orange])
    }

    /// D-87：卡片显示最近加入的集合的颜色；移出或删除这个集合后退回到另一个集合。
    @Test func membershipsPreferTheMostRecentlyJoinedCollection() async throws {
        let work = try database.createCollection(named: "Work")
        let travel = try database.createCollection(named: "Travel")
        let item = try insert("ticket")
        let other = try insert("not in a collection")
        let rowID = try #require(item.rowID)
        try database.addItems([item.id], to: travel.id, at: Date(timeIntervalSince1970: 2))
        try database.addItems([item.id], to: work.id, at: Date(timeIntervalSince1970: 1))

        var memberships = try await memberships()
        #expect(memberships[rowID] == travel.id)
        #expect(try memberships[#require(other.rowID)] == nil)

        try database.deleteCollection(travel.id)
        memberships = try await self.memberships()
        #expect(memberships[rowID] == work.id)

        try database.removeItems([item.id], from: work.id)
        memberships = try await self.memberships()
        #expect(memberships[rowID] == nil)
    }

    @Test func anItemCanBelongToSeveralCollections() async throws {
        let work = try database.createCollection(named: "Work")
        let travel = try database.createCollection(named: "Travel")
        let ticket = try insert("ticket")
        let notes = try insert("notes")

        #expect(try Set(database.addItems([ticket.id, notes.id], to: work.id)) == [ticket.id, notes.id])
        #expect(try database.addItems([ticket.id], to: travel.id) == [ticket.id])
        // 已经在集合中的不重复加入
        #expect(try database.addItems([ticket.id], to: work.id).isEmpty)

        #expect(try await counts() == ["Work": 2, "Travel": 1])
        #expect(try database.collectionIDs(containingAll: [ticket.id]) == [work.id, travel.id])
        #expect(try database.collectionIDs(containingAll: [ticket.id, notes.id]) == [work.id])
    }

    @Test func addingRecordsWhenTheCollectionWasLastUsed() throws {
        let work = try database.createCollection(named: "Work", at: Date(timeIntervalSince1970: 0))
        let later = Date(timeIntervalSince1970: 1_000)
        try database.addItems([try insert("a").id], to: work.id, at: later)

        #expect(try database.collections().first?.lastUsedAt == later)
    }

    @Test func removingFromACollectionKeepsTheItem() async throws {
        let work = try database.createCollection(named: "Work")
        let item = try insert("report")
        try database.addItems([item.id], to: work.id)

        #expect(try database.removeItems([item.id], from: work.id) == 1)
        #expect(try await counts() == ["Work": 0])
        #expect(try database.item(id: item.id) != nil)
    }

    @Test func deletingACollectionKeepsItsItems() throws {
        let work = try database.createCollection(named: "Work")
        let item = try insert("report")
        try database.addItems([item.id], to: work.id)

        try database.deleteCollection(work.id)

        #expect(try database.collections().isEmpty)
        #expect(try database.items(in: .library).map(\.id) == [item.id])
    }

    @Test func countsOnlyItemsStillInTheLibrary() async throws {
        let work = try database.createCollection(named: "Work")
        let kept = try insert("kept")
        let deleted = try insert("deleted")
        let unpinned = try insert("unpinned")
        try database.addItems([kept.id, deleted.id, unpinned.id], to: work.id)

        try database.markDeleted([deleted.id])
        try database.move([unpinned.id], to: .clipboard)

        #expect(try await counts() == ["Work": 1])
        // 从「最近删除」恢复后仍在集合中
        try database.restore([deleted.id])
        #expect(try await counts() == ["Work": 2])
    }

    @Test func deletingAnItemPermanentlyRemovesItFromCollections() throws {
        let work = try database.createCollection(named: "Work")
        let item = try insert("report")
        try database.addItems([item.id], to: work.id)

        try database.deletePermanently([item.id])

        #expect(try database.collectionIDs(containingAll: [item.id]).isEmpty)
        let members = try database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collectionItem")
        }
        #expect(members == 0)
    }

    @Test func stacksJoinAsAWhole() throws {
        let work = try database.createCollection(named: "Work")
        let stack = try database.insert(
            Item(zone: .library, kind: .file, title: "a, b"),
            files: [Item(zone: .library, kind: .file, title: "a"), Item(zone: .library, kind: .file, title: "b")])
        let child = try database.files(in: stack)[0]

        #expect(try database.addItems([child.id], to: work.id).isEmpty)
        #expect(try database.addItems([stack.id], to: work.id) == [stack.id])
    }
}
