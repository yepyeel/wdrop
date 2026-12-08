import AgentProtocol
import Core
import Foundation
import GRDB
import ImageIO
import Search
import Storage
import UniformTypeIdentifiers

struct AgentToolOutcome {
    let result: AgentToolResult
    let itemIDs: [Item.ID]

    init(_ result: AgentToolResult, itemIDs: [Item.ID] = []) {
        self.result = result
        self.itemIDs = itemIDs
    }
}

struct AgentReadTools {
    let library: Library
    let visibility: AgentItemVisibility

    /// MC-13: collection counts follow the same restrictions as item searches.
    func listCollections() throws -> AgentToolOutcome {
        guard visibility.zones?.contains(.library) == true else { throw AgentToolError.zoneNotAllowed }
        let collections = try library.database.writer.read { db in
            let allowed = visibility.condition()
            let counts = try Row.fetchAll(
                db,
                sql: """
                    SELECT collectionItem.collectionRowID AS rowID, COUNT(*) AS itemCount
                    FROM collectionItem JOIN item ON item.rowID = collectionItem.itemRowID
                    WHERE item.zone = 'library' AND item.parentRowID IS NULL AND \(allowed.sql)
                    GROUP BY collectionItem.collectionRowID
                    """,
                arguments: StatementArguments(allowed.arguments)
            ).reduce(into: [Int64: Int64]()) { $0[$1["rowID"]] = $1["itemCount"] }
            return try AppDatabase.collections(in: db)
                .filter { !visibility.excludedCollections.contains($0.id) }
                .map { collection -> AgentJSON in
                    [
                        "id": .string(collection.id.uuidString), "name": .string(collection.name),
                        "item_count": .integer(collection.rowID.flatMap { counts[$0] } ?? 0),
                    ]
                }
        }
        return AgentToolOutcome(.success(["collections": .array(collections)]))
    }

    private struct Cursor: Codable {
        let before: AgentSearchConstraints.PageBoundary?
        let offset: Int

        static func decode(_ raw: String?) throws -> Self? {
            guard let raw else { return nil }
            guard raw.utf8.count <= 512, let bytes = Data(base64Encoded: raw),
                let cursor = try? JSONDecoder().decode(Self.self, from: bytes),
                (0...1_000_000).contains(cursor.offset)
            else { throw AgentToolError.invalidArgument }
            return cursor
        }

        func encode() throws -> String { try JSONEncoder().encode(self).base64EncodedString() }
    }

    func search(_ arguments: AgentArguments, categoryNames: [String: [String]]) throws -> AgentToolOutcome {
        let query = try arguments.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard query.utf8.count <= 4_096 else { throw AgentToolError.tooLarge }
        let zone = try arguments.parse("zone", with: Zone.init(rawValue:))
        let collection = try arguments.id("collection_id")
        let zones = visibility.zones ?? Set(Zone.allCases)
        if let zone, !zones.contains(zone) { throw AgentToolError.zoneNotAllowed }
        if let collection {
            guard zones.contains(.library) else { throw AgentToolError.zoneNotAllowed }
            guard !visibility.excludedCollections.contains(collection) else { throw AgentToolError.notFound }
            guard zone == nil || zone == .library else { throw AgentToolError.invalidArgument }
        }
        let scope = collection.map(ItemSearch.Scope.collection) ?? zone.map(ItemSearch.Scope.zone) ?? .zones(zones)
        let limit = min(50, try arguments.int("limit", default: 20, range: 1...Int.max))
        let cursor = try Cursor.decode(arguments.string("cursor"))
        let since = try arguments.date("since")
        let until = try arguments.date("until")
        let filter = ItemFilter(
            kind: try arguments.parse("kind", with: ItemKind.init(rawValue:)),
            storage: try arguments.parse("storage", with: StorageMode.init(rawValue:)), since: since)
        var search = ItemSearch(query: query, in: scope, filter: filter, limit: limit + 1) { term in
            categoryNames.keys.filter { key in
                categoryNames[key]?.contains { $0.localizedCaseInsensitiveContains(term) } == true
            }.sorted()
        }
        var constraints = AgentSearchConstraints(visibility: visibility)
        constraints.sourceApp = try arguments.string("source_app")
        if let category = try arguments.string("category") {
            let matched = categoryNames.keys.filter { key in
                key == category
                    || categoryNames[key]?.contains { $0.localizedCaseInsensitiveCompare(category) == .orderedSame }
                        == true
            }
            constraints.categoryKeys = matched.isEmpty ? [category] : matched.sorted()
        }
        constraints.until = until
        constraints.before = query.isEmpty ? cursor?.before : nil
        constraints.offset = query.isEmpty ? 0 : cursor?.offset ?? 0
        search.agentConstraints = constraints

        let request = search
        let rows = try library.database.writer.read { db in try request.fetchRows(db) }
        let page = rows.prefix(limit)
        var response: [String: AgentJSON] = [
            "items": .array(
                page.map { row in
                    var fields = Self.metadata(row.item, size: row.size)
                    let summary = row.item.isStack ? row.item.title : row.item.excerpt ?? ""
                    fields["summary"] = .string(String(summary.prefix(200)))
                    return .object(fields)
                })
        ]
        if rows.count > limit, let last = page.last?.item, let rowID = last.rowID {
            let boundary = AgentSearchConstraints.PageBoundary(date: last.createdAt, rowID: rowID)
            let next = Cursor(
                before: query.isEmpty ? boundary : nil,
                offset: query.isEmpty ? 0 : constraints.offset + limit)
            response["next_cursor"] = .string(try next.encode())
        }
        return AgentToolOutcome(.success(response), itemIDs: page.map(\.id))
    }

    func get(_ arguments: AgentArguments) throws -> AgentToolOutcome {
        let id = try arguments.requiredID("id")
        let offset = try arguments.int("offset", default: 0, range: 0...Int.max)
        let maxChars = try arguments.int("max_chars", default: 20_000, range: 1...100_000)
        let snapshot = try library.database.writer.read { db in
            let item = try self.find(id, in: db)
            let members =
                item.isStack
                ? try Item.filter(Item.Columns.parentRowID == item.rowID).order(Item.Columns.rowID).fetchAll(db)
                : []
            let image = item.kind == .image && !item.isFile ? try Self.imageRepresentation(id, in: db) : nil
            let text = try self.fullText(item, in: db)
            let size = try Int64.fetchOne(
                db, sql: "SELECT \(ItemRow.displaySize) FROM item WHERE id = ?", arguments: [id])
            return (item: item, members: members, image: image, text: text, size: size)
        }
        let item = snapshot.item
        var response = Self.metadata(item, size: snapshot.size ?? 0)
        var itemIDs = [id]
        if item.isStack {
            response["members"] = .array(snapshot.members.map { .object(Self.metadata($0, size: $0.byteSize ?? 0)) })
            itemIDs += snapshot.members.map(\.id)
        }
        if let text = snapshot.text {
            let remainder = text.dropFirst(offset)
            let part = remainder.prefix(maxChars)
            response["text"] = .string(String(part))
            response["has_more"] = .bool(part.endIndex != remainder.endIndex)
            if part.endIndex != remainder.endIndex {
                response["next_offset"] = .integer(Int64(offset + part.count))
            }
        }
        let preview = try imagePreview(for: item, representation: snapshot.image)
        return AgentToolOutcome(.success(response, image: preview), itemIDs: itemIDs)
    }

    func export(_ arguments: AgentArguments) throws -> AgentToolOutcome {
        let id = try arguments.requiredID("id")
        let rules = AgentFileRules(paths: library.store.paths)
        let (item, copyURL) = try library.store.withExclusiveAccess { () throws -> (Item, URL?) in
            try Task.checkCancellation()
            let snapshot = try library.database.writer.read { db in
                let item = try self.find(id, in: db)
                let image = item.kind == .image && !item.isFile ? try Self.imageRepresentation(id, in: db) : nil
                return (item, image)
            }
            let (item, image) = snapshot
            guard !item.isStack else { throw AgentToolError.invalidArgument }
            if item.storage == .reference { return (item, nil) }
            let url = try Self.withExportErrors {
                if let hash = item.blobHash {
                    return try library.store.exportForAgent(
                        hash, named: item.exportName, validate: rules.validateDirectory)
                }
                if let image {
                    let fileExtension = UTType(image.type)?.preferredFilenameExtension ?? "png"
                    let name = item.title
                    let matchesExtension =
                        (name as NSString).pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame
                    return try library.store.exportForAgent(
                        image.data, named: matchesExtension ? name : name + "." + fileExtension)
                }
                throw AgentToolError.invalidArgument
            }
            return (item, url)
        }

        if let copyURL {
            return AgentToolOutcome(
                .success([
                    "path": .string(copyURL.path(percentEncoded: false)),
                    "expires_at": .string(Date.now.addingTimeInterval(86_400).ISO8601Format()),
                ]), itemIDs: [id])
        }

        // MC-12: resolving and scanning an external reference must not block content-store writes.
        let url = try Self.withExportErrors {
            try Task.checkCancellation()
            let url = try referenceURL(item, rules: rules)
            try rules.validateDirectory(url)
            return url
        }
        try Task.checkCancellation()
        let current = try library.database.writer.read { db in try self.find(id, in: db) }
        guard current.storage == .reference, current.bookmark == item.bookmark,
            current.lastKnownPath == item.lastKnownPath
        else { throw AgentToolError.fileUnavailable }
        return AgentToolOutcome(.success(["path": .string(url.path(percentEncoded: false))]), itemIDs: [id])
    }

    private static func withExportErrors(_ export: () throws -> URL) throws -> URL {
        do {
            return try export()
        } catch let error as AgentToolError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentToolError.fileUnavailable
        }
    }

    func find(_ id: Item.ID, in db: Database) throws -> Item {
        if let item = try visibility.item(id, in: db) { return item }
        var withoutScope = visibility
        withoutScope.zones = nil
        withoutScope.clipboardSince = nil
        if try withoutScope.item(id, in: db) != nil { throw AgentToolError.zoneNotAllowed }
        throw AgentToolError.notFound
    }

    private func fullText(_ item: Item, in db: Database) throws -> String? {
        guard !item.isStack, item.kind != .image else { return nil }
        if !item.isFile, item.kind == .text || item.kind == .richText,
            let representation = try AppDatabase.firstRepresentation(
                of: item.id, matchingType: { $0 == UTType.utf8PlainText.identifier }, in: db),
            let text = String(data: representation.data, encoding: .utf8)
        {
            return text
        }
        return item.excerpt
    }

    private static func imageRepresentation(_ id: Item.ID, in db: Database) throws -> Representation? {
        try AppDatabase.firstRepresentation(of: id, matchingType: { UTType($0)?.conforms(to: .image) == true }, in: db)
    }

    private func imagePreview(for item: Item, representation: Representation?) throws -> AgentToolResult.Image? {
        guard !item.isStack, item.kind == .image else { return nil }
        try Task.checkCancellation()
        let source: CGImageSource?
        if let representation {
            source = CGImageSourceCreateWithData(representation.data as CFData, nil)
        } else if item.isFile {
            let url: URL?
            if item.storage == .reference {
                url = try? referenceURL(item, rules: AgentFileRules(paths: library.store.paths))
            } else {
                url = library.currentURL(of: item)
            }
            source = url.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
        } else {
            source = nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_600,
        ]
        guard let source,
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let formats: [UTType] = image.bitsPerComponent == 8 && Self.prefersJPEG(source) ? [.jpeg, .png] : [.png]
        for format in formats {
            guard let data = CFDataCreateMutable(nil, 0),
                let destination = CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil)
            else { continue }
            let properties =
                format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary : nil
            CGImageDestinationAddImage(destination, image, properties)
            guard CGImageDestinationFinalize(destination) else { continue }
            return AgentToolResult.Image(data: data as Data, mimeType: format == .jpeg ? "image/jpeg" : "image/png")
        }
        return nil
    }

    private static func prefersJPEG(_ source: CGImageSource) -> Bool {
        let type = CGImageSourceGetType(source) as String?
        if type == UTType.jpeg.identifier { return true }
        guard type == UTType.heic.identifier || type == UTType.heif.identifier,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        // MC-11: check the source alpha flag. An opaque HEIC thumbnail may have a padded alpha channel.
        return (properties[kCGImagePropertyHasAlpha] as? Bool) != true
    }

    private func referenceURL(_ item: Item, rules: AgentFileRules) throws -> URL {
        guard let source = library.currentURL(of: item), let url = try? library.store.resolve(source),
            !rules.isPrivate(url)
        else { throw AgentToolError.fileUnavailable }
        return url
    }

    private static func metadata(_ item: Item, size: Int64) -> [String: AgentJSON] {
        [
            "id": .string(item.id.uuidString), "title": .string(item.title),
            "zone": .string(item.zone.rawValue), "kind": .string(item.kind.rawValue),
            "storage": .string(item.storage.rawValue), "category": item.category.map(AgentJSON.string) ?? .null,
            "source_app": item.sourceAppName.map(AgentJSON.string) ?? .null,
            "created_at": .string(item.createdAt.ISO8601Format()), "size": .integer(size),
            "is_preview_only": .bool(item.isPreviewOnly), "is_stack": .bool(item.isStack),
        ]
    }
}
