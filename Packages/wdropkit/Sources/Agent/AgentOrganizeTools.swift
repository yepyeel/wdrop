import AgentProtocol
import Core
import Foundation
import GRDB

extension AgentWriteTools {
    private enum CollectionTarget {
        case existing(ItemCollection.ID)
        case new(String)

        init(_ arguments: AgentArguments) throws {
            let id = try arguments.id("collection_id")
            let name = try arguments.string("collection_name")?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch (id, name) {
            case (let id?, nil): self = .existing(id)
            case (nil, let name?) where !name.isEmpty: self = .new(name)
            default: throw AgentToolError.invalidArgument
            }
        }

        func existing(under policy: AgentAccessPolicy, in db: Database) throws -> ItemCollection? {
            guard policy.zones.contains(.library) else { throw AgentToolError.zoneNotAllowed }
            guard case .existing(let id) = self else { return nil }
            guard !policy.excludedCollections.contains(id),
                let collection = try ItemCollection.filter(ItemCollection.Columns.id == id).fetchOne(db)
            else { throw AgentToolError.notFound }
            return collection
        }
    }

    /// MC-21、MC-22: the pin, collection membership and activity are one database change.
    func pin(_ tool: AgentTool, arguments: AgentArguments, access: AgentAccessPolicy) throws -> AgentToolOutcome {
        let id = try arguments.requiredID("id")
        let target = tool == .addToCollection ? try CollectionTarget(arguments) : nil
        let original = try library.database.writer.read { db in
            _ = try target?.existing(under: access, in: db)
            return try visibleItem(id, access: access, in: db)
        }
        let rules = AgentFileRules(paths: library.store.paths)
        var collectionID: ItemCollection.ID?
        try withStorageErrors {
            try library.pinForAgent(
                original, convertsReferences: access.convertsReferencesWhenPinning,
                largeFileThreshold: access.largeFileThreshold, validate: rules.validateImport
            ) { originals, converted in
                collectionID = try commit(tool) { db, current in
                    let item = try visibleItem(id, access: current, in: db)
                    let collection = try target?.existing(under: current, in: db)
                    if target != nil, item.zone == .library, item.parentRowID != nil {
                        // ST-24: a stack already in the Library joins a collection as a whole.
                        throw AgentToolError.needsUser
                    }
                    if !converted.isEmpty {
                        guard current.convertsReferencesWhenPinning else { throw AgentToolError.needsUser }
                        try requireSameReferences(originals, for: item, in: db)
                        try AppDatabase.updateStorage(converted, zone: .library, in: db)
                    } else if item.zone != .library {
                        _ = try AppDatabase.move([id], to: .library, in: db)
                    }

                    let destination: ItemCollection?
                    if case .new(let name) = target {
                        destination = try AppDatabase.createCollection(named: name, in: db)
                    } else {
                        destination = collection
                    }
                    if let destination {
                        _ = try AppDatabase.addItems([id], to: destination.id, in: db)
                    }
                    return (destination?.id, [id])
                }
            }
        }

        var data: [String: AgentJSON] = ["id": .string(id.uuidString), "zone": "library"]
        if let collectionID { data["collection_id"] = .string(collectionID.uuidString) }
        return AgentToolOutcome(.success(data), itemIDs: [id])
    }

    /// MC-23: a user-set category, including a cleared category, takes precedence.
    func setCategory(_ arguments: AgentArguments, names: [String: [String]]) throws -> AgentToolOutcome {
        let id = try arguments.requiredID("id")
        guard let name = try arguments.string("category")?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty
        else { throw AgentToolError.invalidArgument }
        let key: String
        if names[name] != nil {
            key = name
        } else {
            let matches = names.filter { entry in
                entry.value.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
            }
            guard matches.count == 1, let match = matches.keys.first else { throw AgentToolError.invalidArgument }
            key = match
        }
        return try commit(.setCategory) { db, current in
            let item = try visibleItem(id, access: current, in: db)
            guard item.categorySource != .manual else { throw AgentToolError.needsUser }
            try AppDatabase.setAgentCategory(key, for: id, in: db)
            return (AgentToolOutcome(.success(["id": .string(id.uuidString), "category": .string(key)])), [id])
        }
    }

    private func visibleItem(_ id: Item.ID, access: AgentAccessPolicy, in db: Database) throws -> Item {
        try AgentReadTools(library: library, visibility: access.visibility(at: .now)).find(id, in: db)
    }

    private func requireSameReferences(_ originals: [Item], for item: Item, in db: Database) throws {
        var current = [item]
        if item.isStack {
            current += try Item.filter(Item.Columns.parentRowID == item.rowID).fetchAll(db)
        }
        let byID = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, $0) })
        guard current.count == byID.count,
            current.allSatisfy({ current in
                guard let previous = byID[current.id] else { return false }
                return current.zone == previous.zone && current.storage == previous.storage
                    && current.bookmark == previous.bookmark && current.lastKnownPath == previous.lastKnownPath
                    && current.parentRowID == previous.parentRowID && current.isStack == previous.isStack
            })
        else { throw AgentToolError.needsUser }
    }
}
