import Foundation
import GRDB
import Testing

@testable import Core

@Suite struct AgentAccessRecordsTests {
    @Test func upgradesV15AndBacksUpWithoutLosingItemsOrFormats() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "old.sqlite")
        let backups = folder.appending(path: "backups")
        let old = try DatabaseQueue(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v15")
        let original = Item(
            zone: .clipboard, kind: .text, title: "旧资料", searchText: "保留这个",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let formats = [Representation.Content(itemIndex: 0, type: "public.utf8-plain-text", data: Data("保留这个".utf8))]
        let stored = try old.write { db in
            #expect(try !db.tableExists("agentClient"))
            return try AppDatabase.insert(original, representations: formats, in: db)
        }
        try old.close()

        let upgraded = try AppDatabase.open(at: url, backups: backups)
        #expect(try upgraded.item(id: stored.id) == stored)
        #expect(try upgraded.representations(of: stored).map(\.content) == formats)
        let tables = try upgraded.writer.read { db in
            (try db.tableExists("agentClient"), try db.tableExists("agentActivity"))
        }
        #expect(tables.0 && tables.1)

        let before = try #require(
            FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
        let snapshot = try DatabaseQueue(path: before.path)
        let beforeMigration = try snapshot.read { db in
            (
                try db.tableExists("agentActivity"),
                try Item.fetchOne(db, sql: "SELECT * FROM item WHERE id = ?", arguments: [stored.id])
            )
        }
        #expect(!beforeMigration.0)
        #expect(beforeMigration.1 == stored)
    }

    @Test func keepsDecisionsAndPrunesActivityByAgeAndCount() throws {
        let database = try AppDatabase.inMemory()
        let now = Date.now
        let client = AgentClientRecord(
            clientKey: "team:test:fixture", displayName: "Fixture", signingIdentifier: "fixture", executablePath: nil,
            at: now)
        try database.noteAgentCall(client)
        try database.setAgentDecision(.denied, for: client.id)
        var repeatCall = client
        repeatCall.lastCallAt = now.addingTimeInterval(1)
        let decision = try database.noteAgentCall(repeatCall)
        #expect(decision.decision == .denied)
        #expect(decision.lastCallAt.timeIntervalSince(now) > 0.99)

        try database.writer.write { db in
            try db.execute(
                sql: """
                    WITH RECURSIVE sample(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM sample WHERE n < 5001)
                    INSERT INTO agentActivity(clientKey, occurredAt, tool, outcome, itemIDs)
                    SELECT ?, ?, 'search_items', 'ok', '[]' FROM sample
                    """, arguments: [client.id, now])
        }
        try database.pruneAgentActivity(now: now)
        #expect(try database.writer.read { db in try AgentActivityRecord.fetchCount(db) } == 4_500)
        try database.pruneAgentActivity(now: now.addingTimeInterval(31 * 86_400))
        #expect(try database.writer.read { db in try AgentActivityRecord.fetchCount(db) } == 0)
        try database.recordAgentActivity(.init(clientKey: client.id, tool: "get_item", outcome: "not_found"))
        try database.clearAgentActivity()
        #expect(try database.writer.read { db in try AgentActivityRecord.fetchCount(db) } == 0)
        #expect(try database.agentClient(client.id)?.decision == .denied)
    }

    @Test func rejectedCallsCannotEvictSuccessfulActivity() throws {
        let database = try AppDatabase.inMemory()
        let client = AgentClientRecord(
            clientKey: "fixture", displayName: "Fixture", signingIdentifier: nil, executablePath: nil)
        try database.noteAgentCall(client)
        try database.recordAgentActivity(.init(clientKey: client.id, tool: "search_items", outcome: "ok"))
        try database.writer.write { db in
            try db.execute(
                sql: """
                    WITH RECURSIVE sample(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM sample WHERE n < 5000)
                    INSERT INTO agentActivity(clientKey, occurredAt, tool, outcome, itemIDs)
                    SELECT ?, ?, 'search_items', 'rate_limited', '[]' FROM sample
                    """, arguments: [client.id, Date.now])
        }
        try database.recordAgentActivity(.init(clientKey: client.id, tool: "get_item", outcome: "access_denied"))

        try database.writer.read { db in
            let successful = try AgentActivityRecord.filter(Column("outcome") == "ok").fetchCount(db)
            let limited = try AgentActivityRecord.filter(Column("outcome") == "rate_limited").fetchCount(db)
            let denied = try AgentActivityRecord.filter(Column("outcome") == "access_denied").fetchCount(db)
            #expect(successful == 1)
            #expect(limited == 499)
            #expect(denied == 1)
        }
    }

    @Test func upgradingV16KeepsGrantsAndStoresClientRestrictions() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "legacy.sqlite")
        let old = try DatabaseQueue(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v16")
        let now = Date.now
        try old.write { db in
            try db.execute(
                sql: """
                    INSERT INTO agentClient (clientKey, displayName, decision, firstSeenAt, lastCallAt)
                    VALUES ('fixture', 'Fixture', 'allowed', ?, ?)
                    """, arguments: [now, now])
        }
        try old.close()
        let database = try AppDatabase.open(at: url, backups: folder.appending(path: "backups"))
        #expect(try database.agentClient("fixture")?.decision == .allowed)
        #expect(try database.agentClient("fixture")?.access == nil)
        try database.updateAgentAccess(for: "fixture") {
            $0.readZones.remove(.clipboard)
            $0.mayWrite = false
        }
        let limited = try #require(try database.agentClient("fixture"))
        #expect(limited.decision == .allowed)
        #expect(limited.access == AgentClientAccess(readZones: [.shelf, .library], mayWrite: false))
    }

    @Test func upgradingV17RemovesSessionGrantsButKeepsActivityAndGroupsSources() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "session-grants.sqlite")
        let old = try DatabaseQueue(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v17")
        var stable = AgentClientRecord(
            clientKey: "team:fixture:agent", displayName: "Stable Agent", signingIdentifier: "agent",
            executablePath: nil)
        stable.decision = .allowed
        let sessions = [
            AgentClientRecord(
                clientKey: "helper:111:1:0", displayName: "First Agent", signingIdentifier: nil,
                executablePath: "/bin/node"),
            AgentClientRecord(
                clientKey: "helper:222:1:0", displayName: "Second Agent", signingIdentifier: nil,
                executablePath: "/bin/node"),
        ]
        let saved = try old.write { [stable] db in
            try stable.insert(db)
            return try sessions.enumerated().map { index, session in
                var session = session
                session.decision = .allowed
                try session.insert(db)
                let item = try AppDatabase.insert(
                    Item(
                        zone: .shelf, kind: .text, title: "Saved note",
                        sourceApp: Item.agentSourceIdentifier(for: session.clientKey),
                        sourceAppName: session.displayName),
                    representations: [], in: db)
                let ids = String(decoding: try JSONEncoder().encode([item.id]), as: UTF8.self)
                try db.execute(
                    sql: """
                        INSERT INTO agentActivity(rowID, clientKey, occurredAt, tool, outcome, itemIDs)
                        VALUES (?, ?, ?, 'add_to_shelf', 'ok', ?)
                        """, arguments: [index + 11, session.clientKey, Date.now, ids])
                return item
            }
        }
        try old.close()
        let upgraded = try AppDatabase.open(at: url, backups: folder.appending(path: "backups"))
        #expect(try upgraded.agentClient(stable.clientKey)?.decision == .allowed)
        for session in sessions {
            #expect(try upgraded.agentClient(session.clientKey) == nil)
        }
        for item in saved {
            let migrated = try #require(try upgraded.item(id: item.id))
            #expect(migrated.sourceApp == Item.agentSourceIdentifier(for: "runtime:node"))
            #expect(migrated.sourceAppName == "node")
            let previous = try upgraded.writer.read { db in
                try String.fetchOne(db, sql: "SELECT legacyAgentSource FROM item WHERE id = ?", arguments: [item.id])
            }
            #expect(previous == item.sourceApp)
        }
        let activity = try upgraded.writer.read { db in try AgentActivityRecord.order(Column("rowID")).fetchAll(db) }
        #expect(activity.map(\.rowID) == [11, 12])
        #expect(activity.map(\.clientName) == ["First Agent", "Second Agent"])
        #expect(activity.map(\.itemIDs) == saved.map { [$0.id] })
    }

    @Test func activityResolvesLabelsWithoutExposingSensitiveOrDeletedTitles() async throws {
        let database = try AppDatabase.inMemory()
        let client = AgentClientRecord(
            clientKey: "fixture", displayName: "Fixture", signingIdentifier: nil, executablePath: nil)
        try database.noteAgentCall(client)
        let visible = try database.insert(Item(zone: .shelf, kind: .text, title: "Visible note"))
        var removed = Item(zone: .library, kind: .text, title: "Deleted private title")
        removed.deletedAt = .now
        let deleted = try database.insert(removed)
        var hidden = Item(zone: .library, kind: .file, title: "Sensitive private title")
        hidden.isSensitive = true
        let stack = try database.insert(
            Item(zone: .library, kind: .file, title: "Stack with sensitive private title"), files: [hidden])
        let missing = UUID()
        try database.recordAgentActivity(
            .init(
                clientKey: client.id, tool: "search_items", outcome: "ok",
                itemIDs: [visible.id, deleted.id, hidden.id, stack.id, missing]))
        var activity = database.observeAgentActivityEntries().makeAsyncIterator()
        let entries = try await activity.next()
        #expect(
            entries?.first?.items.map(\.status) == [
                .available("Visible note"), .deleted, .sensitive, .sensitive, .deleted,
            ])
        #expect(try database.itemForAgentActivity(id: visible.id)?.id == visible.id)
        #expect(try database.itemForAgentActivity(id: deleted.id) == nil)
        #expect(try database.itemForAgentActivity(id: stack.id) == nil)
    }
}
