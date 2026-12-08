import Core
import Foundation
import GRDB

/// MC-40 through MC-45: reuse one predicate for search, lookup and collection counts.
package struct AgentItemVisibility: Sendable, Equatable {
    package var zones: Set<Zone>?
    package var clipboardSince: Date?
    package let excludedApps: Set<String>
    package let excludedCollections: Set<ItemCollection.ID>

    package init(
        zones: Set<Zone>, clipboardSince: Date?, excludedApps: Set<String>,
        excludedCollections: Set<ItemCollection.ID>
    ) {
        self.zones = zones
        self.clipboardSince = clipboardSince
        self.excludedApps = excludedApps
        self.excludedCollections = excludedCollections
    }

    package func item(_ id: Item.ID, in db: Database) throws -> Item? {
        let visibility = condition(includingParent: true)
        return try Item.fetchOne(
            db, sql: "SELECT item.* FROM item WHERE item.id = ? AND \(visibility.sql)",
            arguments: StatementArguments([id] + visibility.arguments))
    }

    /// A stack stores a combined title, text and OCR index. Exclude the entire stack and its
    /// direct-ID entry points when a member cannot be shown, before applying search or pagination.
    package func condition(includingParent: Bool = false) -> (sql: String, arguments: [any DatabaseValueConvertible]) {
        let row = groupCondition("item")
        guard includingParent else { return row }
        let parent = groupCondition("parent")
        return (
            """
            \(row.sql) AND (item.parentRowID IS NULL OR EXISTS (
                SELECT 1 FROM item parent WHERE parent.rowID = item.parentRowID AND \(parent.sql)
            ))
            """, row.arguments + parent.arguments
        )
    }

    private func groupCondition(_ alias: String) -> (sql: String, arguments: [any DatabaseValueConvertible]) {
        let row = rowCondition(alias)
        let member = rowCondition("protectedMember")
        return (
            """
            \(row.sql) AND (\(alias).isStack = 0 OR NOT EXISTS (
                SELECT 1 FROM item protectedMember
                WHERE protectedMember.parentRowID = \(alias).rowID AND NOT (\(member.sql))
            ))
            """, row.arguments + member.arguments
        )
    }

    private func rowCondition(_ alias: String) -> (sql: String, arguments: [any DatabaseValueConvertible]) {
        var clauses = ["\(alias).deletedAt IS NULL", "\(alias).isSensitive = 0"]
        var values: [any DatabaseValueConvertible] = []
        if let zones {
            guard !zones.isEmpty else { return ("0", []) }
            clauses.append("\(alias).zone IN (\(databaseQuestionMarks(count: zones.count)))")
            values += zones.map(\.rawValue).sorted()
        }
        if let clipboardSince {
            clauses.append(
                "(\(alias).zone != 'clipboard' OR COALESCE(\(alias).addedAt, \(alias).createdAt) >= ?)")
            values.append(clipboardSince)
        }
        if !excludedApps.isEmpty {
            clauses.append(
                "(\(alias).sourceApp IS NULL OR \(alias).sourceApp COLLATE NOCASE NOT IN (\(databaseQuestionMarks(count: excludedApps.count))))"
            )
            values += excludedApps.sorted()
            let oldAgentSources = excludedApps.filter { $0.lowercased().hasPrefix(Item.agentSourcePrefix) }.sorted()
            if !oldAgentSources.isEmpty {
                let placeholders = databaseQuestionMarks(count: oldAgentSources.count)
                clauses.append(
                    "(\(alias).legacyAgentSource IS NULL OR \(alias).legacyAgentSource COLLATE NOCASE NOT IN (\(placeholders)))"
                )
                values += oldAgentSources
            }
        }
        if !excludedCollections.isEmpty {
            clauses.append(
                """
                NOT EXISTS (
                    SELECT 1 FROM collectionItem
                    JOIN itemCollection ON itemCollection.rowID = collectionItem.collectionRowID
                    WHERE collectionItem.itemRowID = \(alias).rowID
                        AND itemCollection.id IN (\(databaseQuestionMarks(count: excludedCollections.count)))
                )
                """)
            values += excludedCollections.sorted { $0.uuidString < $1.uuidString }
        }
        return (clauses.joined(separator: " AND "), values)
    }
}

package struct AgentSearchConstraints: Sendable, Equatable {
    package let visibility: AgentItemVisibility
    package var sourceApp: String?
    package var categoryKeys: [String]?
    package var until: Date?
    package var before: PageBoundary?
    package var offset = 0

    package struct PageBoundary: Sendable, Equatable, Codable {
        package let date: Date
        package let rowID: Int64

        package init(date: Date, rowID: Int64) {
            self.date = date
            self.rowID = rowID
        }
    }

    package init(visibility: AgentItemVisibility) {
        self.visibility = visibility
    }
}
