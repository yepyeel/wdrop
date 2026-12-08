import AgentProtocol
import Core
import Foundation
import GRDB
import Testing

@MainActor
@Suite struct AgentOrganizeTests {
    @Test func collectionCountsRespectExclusionsAndItemVisibility() async throws {
        let fixture = try AgentServiceFixture()
        defer { fixture.remove() }
        try fixture.allow()
        let service = fixture.service()
        let visibleCollection = try fixture.database.createCollection(named: "Visible")
        let hiddenCollection = try fixture.database.createCollection(named: "Excluded")
        let visible = try fixture.database.insert(Item(zone: .library, kind: .text, title: "Visible item"))
        let shared = try fixture.database.insert(Item(zone: .library, kind: .text, title: "Shared with excluded"))
        let ignored = try fixture.database.insert(
            Item(zone: .library, kind: .text, title: "Ignored", sourceApp: "test.app"))
        var secret = Item(zone: .library, kind: .text, title: "Sensitive item")
        secret.isSensitive = true
        let sensitive = try fixture.database.insert(secret)
        try fixture.database.addItems([visible.id, shared.id, ignored.id, sensitive.id], to: visibleCollection.id)
        try fixture.database.addItems([shared.id], to: hiddenCollection.id)
        fixture.policy.excludedApps = ["TEST.APP"]
        fixture.policy.excludedCollections = [hiddenCollection.id]
        let collections = await fixture.call(service, .listCollections)
        let listing = try #require(collections.data["collections"]?.array)
        #expect(listing.count == 1 && listing.first?["name"] == "Visible" && listing.first?["item_count"]?.int == 1)
        let results = await fixture.call(
            service, .searchItems, ["collection_id": .string(visibleCollection.id.uuidString)])
        #expect(results.data["items"]?.array?.count == 1)
        #expect(await fixture.get(service, shared).error == .notFound)
        #expect(await fixture.get(service, ignored).error == .notFound)
        fixture.policy.mayWrite = true
        let intoHidden = await fixture.call(
            service, .addToCollection,
            [
                "id": .string(visible.id.uuidString),
                "collection_id": .string(hiddenCollection.id.uuidString),
            ])
        #expect(intoHidden.error == .notFound)
    }

    @Test func perAgentRestrictionsNeverExpandGlobalAccess() async throws {
        let fixture = try AgentServiceFixture()
        defer { fixture.remove() }
        try fixture.allow()
        let service = fixture.service()
        let clipboard = try fixture.database.insert(Item(zone: .clipboard, kind: .text, title: "Clipboard"))
        let shelf = try fixture.database.insert(Item(zone: .shelf, kind: .text, title: "Shelf"))
        fixture.policy.mayWrite = true
        try fixture.database.updateAgentAccess(for: fixture.peer.key) {
            $0.readZones = [.clipboard, .library]
            $0.mayWrite = false
        }
        #expect(await fixture.get(service, clipboard).error == .zoneNotAllowed)
        #expect(await fixture.get(service, shelf).error == .zoneNotAllowed)
        #expect(await fixture.call(service, .addToShelf, ["text": "denied"]).error == .writeNotAllowed)
        fixture.policy.zones.insert(.clipboard)
        #expect(await fixture.get(service, clipboard).error == nil)

        try fixture.database.updateAgentAccess(for: fixture.peer.key) { $0 = AgentClientAccess() }
        #expect(await fixture.get(service, shelf).error == nil)
        fixture.policy.mayWrite = false
        #expect(await fixture.call(service, .addToShelf, ["text": "still denied"]).error == .writeNotAllowed)
    }

    @Test func collectionAdditionPinsAndCopiesReferencesInOneCall() async throws {
        let fixture = try AgentServiceFixture()
        defer { fixture.remove() }
        try fixture.allow()
        fixture.policy.mayWrite = true
        let service = fixture.service()
        let url = fixture.folder.appending(path: "copy-me.txt")
        try Data("synthetic file".utf8).write(to: url)
        let shelf = try fixture.library.addFiles([url], to: .shelf, as: .reference)
        let added = await fixture.call(
            service, .addToCollection, ["id": .string(shelf.id.uuidString), "collection_name": "New Collection"])
        let collectionID = try #require(added.data["collection_id"]?.string.flatMap(UUID.init(uuidString:)))
        let pinned = try #require(try fixture.database.item(id: shelf.id))
        #expect(pinned.zone == .library && pinned.storage == .copy)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let entries = await fixture.call(service, .searchItems, ["collection_id": .string(collectionID.uuidString)])
        #expect(entries.data["items"]?.array?.count == 1)

        let note = try fixture.database.insert(Item(zone: .shelf, kind: .text, title: "Pin this note"))
        let result = await fixture.call(service, .pinToLibrary, ["id": .string(note.id.uuidString)])
        #expect(result.error == nil && result.data["zone"] == "library")
        #expect(try fixture.database.item(id: note.id)?.zone == .library)
    }

    @Test func failedActivityCommitLeavesReferenceAndCollectionUnchanged() async throws {
        let fixture = try AgentServiceFixture()
        defer { fixture.remove() }
        try fixture.allow()
        fixture.policy.mayWrite = true
        let service = fixture.service()
        let url = fixture.folder.appending(path: "copy-me.txt")
        try Data("synthetic file".utf8).write(to: url)
        let shelf = try fixture.library.addFiles([url], to: .shelf, as: .reference)
        let before = try #require(try fixture.database.item(id: shelf.id))
        try await fixture.database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fixture_organization_error BEFORE INSERT ON agentActivity
                    WHEN new.outcome = 'ok' BEGIN SELECT RAISE(ABORT, 'fixture'); END
                    """)
        }
        let failed = await fixture.call(
            service, .addToCollection, ["id": .string(shelf.id.uuidString), "collection_name": "Should roll back"])
        #expect(failed.error == .unavailable)
        #expect(try fixture.database.collections().isEmpty)
        #expect(try fixture.database.item(id: shelf.id) == before)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func settingCategoryPreservesManualChoicesIncludingClearedCategories() async throws {
        let fixture = try AgentServiceFixture()
        defer { fixture.remove() }
        try fixture.allow()
        fixture.policy.mayWrite = true
        let service = fixture.service()
        let automatic = try fixture.database.insert(Item(zone: .shelf, kind: .text, title: "Uncategorized"))
        let manual = try fixture.database.insert(Item(zone: .shelf, kind: .text, title: "Manually cleared"))
        try fixture.database.setCategory(nil, for: [manual.id])
        let assigned = await fixture.call(
            service, .setCategory, ["id": .string(automatic.id.uuidString), "category": "发票"])
        #expect(assigned.error == nil && assigned.data["category"] == "invoice")
        #expect(try fixture.database.item(id: automatic.id)?.categorySource == .agent)
        let denied = await fixture.call(
            service, .setCategory, ["id": .string(manual.id.uuidString), "category": "invoice"])
        #expect(denied.error == .needsUser)
        #expect(try fixture.database.item(id: manual.id)?.category == nil)
        #expect(try fixture.database.item(id: manual.id)?.categorySource == .manual)
    }
}
