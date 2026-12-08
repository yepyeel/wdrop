import AgentProtocol
import Capture
import Core
import Foundation
import GRDB
import Storage

struct AgentWriteTools {
    let library: Library
    let client: AgentClientRecord
    let sessionApproval: AgentSessionApproval?
    let policy: @Sendable () -> AgentAccessPolicy
    private var sourceName: String { sessionApproval?.interpreter ?? client.displayName }

    /// MC-20: use the same parsing and storage as pasted text and dropped files.
    func addToShelf(_ arguments: AgentArguments, threshold: Int64) throws -> AgentToolOutcome {
        let text = try arguments.string("text")
        let url = try arguments.string("url")
        let paths = try arguments.strings("file_paths")
        guard [text != nil, url != nil, paths != nil].filter({ $0 }).count == 1 else {
            throw AgentToolError.invalidArgument
        }
        let storage = try arguments.parse("storage", with: StorageMode.init(rawValue:)) ?? .copy
        guard storage != .moved else { throw AgentToolError.invalidArgument }
        let title = try arguments.string("title").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let title, title.isEmpty { throw AgentToolError.invalidArgument }

        let sourceKey = sessionApproval.map { "runtime:\($0.interpreter)" } ?? client.clientKey
        let source = Item.agentSourceIdentifier(for: sourceKey)
        let saved: Item
        if let paths {
            guard !paths.isEmpty else { throw AgentToolError.invalidArgument }
            saved = try addFiles(paths, storage: storage, threshold: threshold, title: title, source: source)
        } else {
            guard storage == .copy, let content = text ?? url else { throw AgentToolError.invalidArgument }
            guard content.utf8.count <= 1_048_576 else { throw AgentToolError.tooLarge }
            guard let entry = ClipboardEntry(text: content), url == nil || entry.item.kind == .link else {
                throw AgentToolError.invalidArgument
            }
            var item = entry.item
            item.zone = .shelf
            item.sourceApp = source
            item.sourceAppName = sourceName
            // CB-09: marking the link handled keeps it out of the metadata queue even when enabled.
            if item.kind == .link { item.linkFetchedAt = item.createdAt }
            saved = try insert(item, title: title, representations: entry.representations)
        }

        var result: [String: AgentJSON] = ["added": true]
        if !saved.isSensitive { result["id"] = .string(saved.id.uuidString) }
        return AgentToolOutcome(.success(result), itemIDs: [saved.id])
    }

    private func addFiles(
        _ paths: [String], storage: StorageMode, threshold: Int64, title: String?, source: String
    ) throws -> Item {
        let rules = AgentFileRules(paths: library.store.paths)
        return try withStorageErrors {
            let urls = try paths.map { try rules.importURL($0, store: library.store) }
            return try library.addAgentFiles(
                urls, as: storage, sourceApp: source, sourceAppName: sourceName,
                largeFileThreshold: threshold, validate: rules.validateImport
            ) { item, files in
                try insert(item, title: title, files: files)
            }
        }
    }

    func withStorageErrors<Value>(_ operation: () throws -> Value) throws -> Value {
        do {
            return try operation()
        } catch is CopyNeedsConfirmation {
            throw AgentToolError.needsUser
        } catch let error as StorageError {
            switch error {
            case .notFound, .notReadable, .destinationUnavailable: throw AgentToolError.fileUnavailable
            case .protectedLocation, .insideLibrary: throw AgentToolError.invalidArgument
            case .notEnoughSpace: throw AgentToolError.needsUser
            default: throw error
            }
        }
    }

    private func insert(
        _ item: Item, title: String?, files: [Item] = [], representations: [Representation.Content] = []
    ) throws -> Item {
        var item = item
        if let title {
            item.title = String(title.prefix(200))
            item.isRenamed = true
            item.isSensitive = item.isSensitive || SensitiveContent.contains(in: title)
        }
        let newItem = item
        return try commit(.addToShelf) { db, _ in
            let saved: Item
            if files.isEmpty {
                saved = try AppDatabase.insert(newItem, representations: representations, in: db)
            } else {
                saved = try AppDatabase.insert(newItem, files: files, in: db)
            }
            return (saved, [saved.id])
        }
    }

    /// MC-52、MC-70: recheck the current grant after preparing files, then commit the mutation and audit together.
    func commit<Value: Sendable>(
        _ tool: AgentTool, _ operation: (Database, AgentAccessPolicy) throws -> (Value, [Item.ID])
    ) throws -> Value {
        try Task.checkCancellation()
        return try library.database.writer.write { db in
            try Task.checkCancellation()
            let record = sessionApproval == nil ? try AgentClientRecord.fetchOne(db, key: client.clientKey) : nil
            try AgentAccessService.requireGrant(sessionApproval == nil ? record?.decision : sessionApproval?.decision)
            let current = try writePolicy(limitedBy: record?.access)
            let checkedAt = Date.now
            let (value, ids) = try operation(db, current)
            try AppDatabase.recordAgentActivity(
                AgentActivityRecord(
                    clientKey: client.clientKey, clientName: client.displayName, tool: tool.rawValue, outcome: "ok",
                    itemIDs: ids),
                in: db)
            try Task.checkCancellation()
            if let sessionApproval { try AgentAccessService.requireGrant(sessionApproval.decision) }
            let latest = try writePolicy(limitedBy: record?.access)
            if tool != .addToShelf, latest.visibility(at: checkedAt) != current.visibility(at: checkedAt) {
                throw AgentToolError.zoneNotAllowed
            }
            return value
        }
    }

    private func writePolicy(limitedBy access: AgentClientAccess?) throws -> AgentAccessPolicy {
        let current = policy().limited(by: access)
        guard current.isEnabled else { throw AgentToolError.unavailable }
        guard current.mayWrite else { throw AgentToolError.writeNotAllowed }
        return current
    }
}
