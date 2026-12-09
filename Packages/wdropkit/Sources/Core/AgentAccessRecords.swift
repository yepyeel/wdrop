import CryptoKit
import Foundation
import GRDB

/// MC-55: an Agent can be restricted further than the global read and write settings.
public struct AgentClientAccess: Codable, Equatable, Sendable {
    public var readZones: Set<Zone>
    public var mayWrite: Bool

    public init(readZones: Set<Zone> = Set(Zone.allCases), mayWrite: Bool = true) {
        self.readZones = readZones
        self.mayWrite = mayWrite
    }
}

/// MC-52: decisions belong to a process identity and survive app restarts.
public struct AgentClientRecord: Codable, Equatable, Sendable, Identifiable {
    public enum Decision: String, Codable, Sendable {
        case allowed, denied
    }

    public let clientKey: String
    public var displayName: String
    public var signingIdentifier: String?
    public var executablePath: String?
    public var decision: Decision?
    public var access: AgentClientAccess?
    public let firstSeenAt: Date
    public var lastCallAt: Date
    public var id: String { clientKey }

    public init(
        clientKey: String, displayName: String, signingIdentifier: String?, executablePath: String?,
        at date: Date = .now
    ) {
        self.clientKey = clientKey
        self.displayName = displayName
        self.signingIdentifier = signingIdentifier
        self.executablePath = executablePath
        firstSeenAt = date
        lastCallAt = date
    }

    package static func interpreterName(at path: String) -> String {
        let name = URL(filePath: path).lastPathComponent.lowercased()
        if name == "nodejs" { return "node" }
        if name.hasPrefix("python3.") { return "python3" }
        if name.hasPrefix("python2.") { return "python2" }
        return name
    }
}

extension AgentClientRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "agentClient"
}

/// MC-70: activity records contain identifiers and status, with no tool arguments or returned content.
public struct AgentActivityRecord: Codable, Equatable, Sendable, Identifiable {
    public var rowID: Int64?
    public let clientKey: String
    public let clientName: String?
    public let occurredAt: Date
    public let tool: String
    public let outcome: String
    public let itemIDs: [Item.ID]
    public var id: Int64? { rowID }

    public init(
        clientKey: String, clientName: String? = nil, occurredAt: Date = .now, tool: String, outcome: String,
        itemIDs: [Item.ID] = []
    ) {
        self.clientKey = clientKey
        self.clientName = clientName
        self.occurredAt = occurredAt
        self.tool = tool
        self.outcome = outcome
        self.itemIDs = itemIDs
    }
}

extension AgentActivityRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "agentActivity"
}

extension Item {
    package static func agentSourceIdentifier(for key: String) -> String {
        agentSourcePrefix + ContentFingerprint.hex(SHA256.hash(data: Data(key.utf8)))
    }
}

/// MC-71: resolve the current display label in Settings, keeping content out of the audit log.
public struct AgentActivityItem: Equatable, Sendable, Identifiable {
    public enum Status: Equatable, Sendable {
        case available(String)
        case deleted, sensitive
    }

    public let id: Item.ID
    public let status: Status
}

public struct AgentActivityEntry: Equatable, Sendable, Identifiable {
    public let record: AgentActivityRecord
    public let items: [AgentActivityItem]
    public var id: Int64? { record.id }
}

extension AppDatabase {
    static func createAgentAccessTables(_ db: Database) throws {
        try db.create(table: AgentClientRecord.databaseTableName) { table in
            table.primaryKey("clientKey", .text)
            table.column("displayName", .text).notNull()
            table.column("signingIdentifier", .text)
            table.column("executablePath", .text)
            table.column("decision", .text)
            table.column("firstSeenAt", .datetime).notNull()
            table.column("lastCallAt", .datetime).notNull()
        }
        try db.create(table: AgentActivityRecord.databaseTableName) { table in
            table.primaryKey("rowID", .integer)
            table.column("clientKey", .text).notNull()
                .references(AgentClientRecord.databaseTableName, onDelete: .cascade)
            table.column("occurredAt", .datetime).notNull().indexed()
            table.column("tool", .text).notNull()
            table.column("outcome", .text).notNull()
            table.column("itemIDs", .text).notNull()
        }
    }

    /// MC-54, MC-70: the log outlives temporary authorization and keeps the original display name.
    static func migrateSessionAgentRecords(_ db: Database) throws {
        try db.create(table: "agentActivity_v18") { table in
            table.primaryKey("rowID", .integer)
            table.column("clientKey", .text).notNull()
            table.column("clientName", .text)
            table.column("occurredAt", .datetime).notNull()
            table.column("tool", .text).notNull()
            table.column("outcome", .text).notNull()
            table.column("itemIDs", .text).notNull()
        }
        try db.execute(
            sql: """
                INSERT INTO agentActivity_v18 (rowID, clientKey, clientName, occurredAt, tool, outcome, itemIDs)
                SELECT activity.rowID, activity.clientKey, client.displayName, activity.occurredAt,
                    activity.tool, activity.outcome, activity.itemIDs
                FROM agentActivity activity LEFT JOIN agentClient client ON client.clientKey = activity.clientKey
                """)
        try db.drop(table: "agentActivity")
        try db.rename(table: "agentActivity_v18", to: "agentActivity")
        try db.create(index: "agentActivity_on_occurredAt", on: "agentActivity", columns: ["occurredAt"])

        try db.alter(table: "item") { $0.add(column: "legacyAgentSource", .text) }
        // Read the v17 columns directly. Later versions of AgentClientRecord may require other columns.
        let sessions = try Row.fetchAll(
            db, sql: "SELECT clientKey, executablePath FROM agentClient WHERE clientKey GLOB 'helper:*'")
        guard !sessions.isEmpty else { return }
        try db.create(table: "legacyAgentSources", options: .temporary) { table in
            table.primaryKey("oldSource", .text)
            table.column("source", .text).notNull()
            table.column("name", .text).notNull()
        }
        for session in sessions {
            let key: String = session["clientKey"]
            guard let path: String = session["executablePath"] else { continue }
            let interpreter = AgentClientRecord.interpreterName(at: path)
            let source = Item.agentSourceIdentifier(for: "runtime:\(interpreter)")
            try db.execute(
                sql: "INSERT INTO legacyAgentSources(oldSource, source, name) VALUES (?, ?, ?)",
                arguments: [Item.agentSourceIdentifier(for: key), source, interpreter])
        }
        try db.execute(
            sql: """
                UPDATE item SET legacyAgentSource = item.sourceApp, sourceApp = migrated.source, sourceAppName = migrated.name
                FROM legacyAgentSources migrated WHERE item.sourceApp = migrated.oldSource
                """)
        try db.drop(table: "legacyAgentSources")
        try db.execute(sql: "DELETE FROM agentClient WHERE clientKey GLOB 'helper:*'")
    }

    /// Refresh last-call metadata and read the decision in one transaction. A concurrent call
    /// cannot overwrite a user's decision in Settings.
    @discardableResult
    public func noteAgentCall(_ incoming: AgentClientRecord) throws -> AgentClientRecord {
        try writer.write { db in
            if var existing = try AgentClientRecord.fetchOne(db, key: incoming.clientKey) {
                existing.lastCallAt = max(existing.lastCallAt, incoming.lastCallAt)
                try existing.update(db, columns: ["lastCallAt"])
                return existing
            }
            try incoming.insert(db)
            return incoming
        }
    }

    public func agentClient(_ key: String) throws -> AgentClientRecord? {
        try writer.read { db in try AgentClientRecord.fetchOne(db, key: key) }
    }

    public func setAgentDecision(_ decision: AgentClientRecord.Decision, for key: String) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE agentClient SET decision = ? WHERE clientKey = ?", arguments: [decision.rawValue, key])
        }
    }

    public func updateAgentAccess(for key: String, _ update: (inout AgentClientAccess) -> Void) throws {
        try writer.write { db in
            guard var record = try AgentClientRecord.fetchOne(db, key: key) else { return }
            let inherited = AgentClientAccess()
            var access = record.access ?? inherited
            update(&access)
            record.access = access == inherited ? nil : access
            try record.update(db, columns: ["access"])
        }
    }

    public func observeAgentClients() -> AsyncValueObservation<[AgentClientRecord]> {
        ValueObservation.trackingConstantRegion { db in
            try AgentClientRecord.order(Column("lastCallAt").desc, Column("clientKey")).fetchAll(db)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    public func recordAgentActivity(_ activity: AgentActivityRecord) throws {
        try writer.write { db in try Self.recordAgentActivity(activity, in: db) }
    }

    package static func recordAgentActivity(_ activity: AgentActivityRecord, in db: Database) throws {
        try activity.insert(db)
        try pruneAgentActivity(in: db, now: activity.occurredAt)
    }

    public func pruneAgentActivity(now: Date = .now) throws {
        try writer.write { db in try Self.pruneAgentActivity(in: db, now: now) }
    }

    public func clearAgentActivity() throws {
        _ = try writer.write { db in try AgentActivityRecord.deleteAll(db) }
    }

    public func observeAgentActivity(limit: Int = 100) -> AsyncValueObservation<[AgentActivityRecord]> {
        ValueObservation.trackingConstantRegion { db in
            try Self.recentAgentActivity(in: db, limit: limit)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    public func observeAgentActivityEntries(limit: Int = 20) -> AsyncValueObservation<[AgentActivityEntry]> {
        ValueObservation.trackingConstantRegion { db in
            // 无论最近活动是否为空，显式注册 item 表访问，确保条目改名/删除/敏感标记变动始终刷新。
            try db.registerAccess(to: Item.all())
            let records = try Self.recentAgentActivity(in: db, limit: limit)
            let ids = Array(Set(records.flatMap(\.itemIDs)))
            let targets = try Self.activityTargets(ids, in: db)
            return records.map { record in
                AgentActivityEntry(
                    record: record,
                    items: record.itemIDs.map { AgentActivityItem(id: $0, status: targets[$0] ?? .deleted) })
            }
        }
        .removeDuplicates()
        .values(in: writer)
    }

    public func itemForAgentActivity(id: Item.ID) throws -> Item? {
        try writer.read { db in
            guard case .available? = try Self.activityTargets([id], in: db)[id] else { return nil }
            return try Item.filter(Item.Columns.id == id).fetchOne(db)
        }
    }

    private static func activityTargets(_ ids: [Item.ID], in db: Database) throws -> [Item.ID: AgentActivityItem.Status]
    {
        var targets: [Item.ID: AgentActivityItem.Status] = [:]
        for start in stride(from: 0, to: ids.count, by: 400) {
            let batch = ids[start..<min(start + 400, ids.count)]
            let placeholders = databaseQuestionMarks(count: batch.count)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    WITH targets AS (
                        SELECT item.id, item.title,
                            item.deletedAt IS NOT NULL OR parent.deletedAt IS NOT NULL AS deleted,
                            item.isSensitive = 1 OR COALESCE(parent.isSensitive, 0) = 1 OR EXISTS (
                                SELECT 1 FROM item member
                                WHERE member.parentRowID = COALESCE(parent.rowID, item.rowID) AND member.isSensitive = 1
                            ) AS sensitive
                        FROM item LEFT JOIN item parent ON parent.rowID = item.parentRowID
                        WHERE item.id IN (\(placeholders))
                    )
                    SELECT id, deleted, sensitive, CASE WHEN deleted OR sensitive THEN NULL ELSE title END AS title
                    FROM targets
                    """,
                arguments: StatementArguments(batch))
            for row in rows {
                let id: Item.ID = row["id"]
                let deleted: Bool = row["deleted"]
                let title: String? = row["title"]
                targets[id] = deleted ? .deleted : title.map(AgentActivityItem.Status.available) ?? .sensitive
            }
        }
        return targets
    }

    private static let agentActivityRetention: TimeInterval = 30 * 24 * 60 * 60
    private static let agentSuccessActivityLimit = 4_500
    private static let agentFailureActivityLimit = 500

    private static func pruneAgentActivity(in db: Database, now: Date) throws {
        // MC-70, MC-72: each attempt is recorded, but failures cannot displace successful calls.
        // 拆为按索引命中的独立语句，利用 agentActivity_on_occurredAt 与 agentActivity_on_outcome_rowID 避免全表扫描。
        try db.execute(
            sql: "DELETE FROM agentActivity WHERE occurredAt < ?",
            arguments: [now.addingTimeInterval(-agentActivityRetention)])
        if let okCutoff = try Int64.fetchOne(
            db,
            sql: "SELECT rowID FROM agentActivity WHERE outcome = 'ok' ORDER BY rowID DESC LIMIT 1 OFFSET ?",
            arguments: [agentSuccessActivityLimit])
        {
            try db.execute(
                sql: "DELETE FROM agentActivity WHERE outcome = 'ok' AND rowID <= ?",
                arguments: [okCutoff])
        }
        if let failCutoff = try Int64.fetchOne(
            db,
            sql: "SELECT rowID FROM agentActivity WHERE outcome != 'ok' ORDER BY rowID DESC LIMIT 1 OFFSET ?",
            arguments: [agentFailureActivityLimit])
        {
            try db.execute(
                sql: "DELETE FROM agentActivity WHERE outcome != 'ok' AND rowID <= ?",
                arguments: [failCutoff])
        }
    }

    private static func recentAgentActivity(in db: Database, limit: Int) throws -> [AgentActivityRecord] {
        try AgentActivityRecord
            .filter(Column("occurredAt") >= Date.now.addingTimeInterval(-agentActivityRetention))
            .order(Column("occurredAt").desc, Column("rowID").desc)
            .limit(limit)
            .fetchAll(db)
    }
}
