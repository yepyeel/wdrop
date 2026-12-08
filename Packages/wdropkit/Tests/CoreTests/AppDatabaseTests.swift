import Foundation
import GRDB
import Testing

@testable import Core

struct AppDatabaseTests {
    private static func makeDirectory() throws -> URL {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func opensInWALMode() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let database = try AppDatabase.open(at: directory.appending(path: "test.sqlite"))
        let journalMode = try database.writer.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode")
        }

        #expect(journalMode == "wal")
    }

    @Test func previewReadsTheFirstMatchingRepresentationInPasteboardOrder() throws {
        let database = try AppDatabase.inMemory()
        let formats: [Representation.Content] = [
            .init(itemIndex: 1, type: "public.rtf", data: Data("later item".utf8)),
            .init(itemIndex: 1, type: "public.png", data: Data("later item image".utf8)),
            .init(itemIndex: 0, type: "public.html", data: Data("unrelated".utf8)),
            .init(itemIndex: 0, type: "public.rtf", data: Data("first RTF".utf8)),
            .init(itemIndex: 0, type: "public.tiff", data: Data("first image".utf8)),
            .init(itemIndex: 0, type: "public.png", data: Data("second image".utf8)),
            .init(itemIndex: 0, type: "public.rtf", data: Data("second RTF".utf8)),
        ]
        let item = try database.insert(
            Item(zone: .clipboard, kind: .richText, title: "Mixed formats"), representations: formats)

        #expect(try database.firstRepresentationData(of: item.id, type: "public.rtf") == formats[3].data)
        #expect(
            try database.firstRepresentationData(
                of: item.id,
                matchingType: {
                    $0 == "public.tiff" || $0 == "public.png"
                }) == formats[4].data)
        #expect(try database.firstRepresentationData(of: item.id, type: "public.jpeg") == nil)
        #expect(try database.firstRepresentationData(of: item.id, matchingType: { _ in false }) == nil)
        #expect(
            try database.representations(of: item).map(\.content) == Array(formats[2...]) + Array(formats.prefix(2)))
    }

    @Test func deletedCardCannotReadFormatsFromAReusedRowID() throws {
        let database = try AppDatabase.inMemory()
        let format: Representation.Content = .init(itemIndex: 0, type: "public.png", data: Data([42]))
        let oldItem = try database.insert(Item(zone: .clipboard, kind: .image, title: "Old"))
        try database.deletePermanently([oldItem.id])
        let newItem = try database.insert(
            Item(zone: .clipboard, kind: .image, title: "New"), representations: [format])
        try #require(oldItem.rowID == newItem.rowID)
        #expect(try database.firstRepresentationData(of: oldItem.id, type: format.type) == nil)
        #expect(try database.firstRepresentationData(of: oldItem.id, matchingType: { _ in true }) == nil)
        #expect(try database.firstRepresentationData(of: newItem.id, type: format.type) == format.data)
    }

    @Test func appliesEveryMigration() throws {
        let database = try AppDatabase.inMemory()

        let (completed, tables, columns) = try database.writer.read { db in
            (
                try AppDatabase.migrator.hasCompletedMigrations(db),
                try ["item", "representation", "item_fts", "siteIcon", "itemCollection", "collectionItem"].filter {
                    try db.tableExists($0)
                },
                try Set(db.columns(in: "item").map(\.name))
            )
        }

        #expect(completed)
        #expect(tables == ["item", "representation", "item_fts", "siteIcon", "itemCollection", "collectionItem"])
        // PRD-00 §8.2 的字段（`representations` 在单独的表里），加上剪贴板去重、大小上限、堆、正文摘录、分类队列、
        // 链接标题、重命名、放进来的时间和旧 Agent 来源用到的几列
        #expect(
            columns == [
                "rowID", "id", "zone", "storage", "kind", "title", "searchText",
                "category", "categorySource", "categoryConfidence", "categoryModel",
                "bookmark", "lastKnownPath", "blobHash", "byteSize", "originalPath", "parentRowID",
                "sourceApp", "sourceAppName", "sourceURL", "health", "isSensitive", "contentHash", "isPreviewOnly",
                "isStack", "extractedAt", "recognizedText", "recognizedAt", "classifiedAt", "categorySuggestion",
                "linkFetchedAt", "sensitivityOverride",
                "isRenamed", "classificationRequest", "classificationForcesRequest", "createdAt", "addedAt",
                "lastUsedAt",
                "useCount", "expiresAt", "deletedAt", "syncVersion", "legacyAgentSource",
            ])
    }

    /// v2：升级前已有的堆（有子条目的条目）补上堆的标记，其他条目不变。
    @Test func migrationMarksExistingStacks() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v1")
        try queue.write { db in
            let columns =
                "id, zone, storage, kind, title, searchText, isSensitive, isPreviewOnly, createdAt, lastUsedAt, useCount, syncVersion"
            let values =
                "?, 'clipboard', 'reference', 'file', ?, '', 0, 0, '2026-10-28 00:00:00', '2026-10-28 00:00:00', 0, 0"
            for title in ["堆", "单个文件"] {
                try db.execute(sql: "INSERT INTO item (\(columns)) VALUES (\(values))", arguments: [UUID(), title])
            }
            try db.execute(
                sql: "INSERT INTO item (\(columns), parentRowID) VALUES (\(values), 1)", arguments: [UUID(), "子文件"])
        }

        let database = try AppDatabase(queue)

        let stacks = try database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT title FROM item WHERE isStack = 1")
        }
        #expect(stacks == ["堆"])
    }

    /// JV-10、JV-21：新增请求字段不能清空已有条目或把旧条目自动加入队列。
    @Test func classificationQueueMigrationPreservesV8Data() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v8")
        let id = UUID()
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO item (id, zone, storage, kind, title, searchText, isSensitive, isPreviewOnly,
                        createdAt, lastUsedAt, useCount, syncVersion, category, categorySource)
                    VALUES (?, 'library', 'copy', 'text', '保留手动分类', '原内容', 0, 0,
                        '2026-10-28 00:00:00', '2026-10-28 00:00:00', 0, 0, 'other', 'manual')
                    """, arguments: [id])
        }
        let upgraded = try AppDatabase(queue)
        let item = try #require(try upgraded.item(id: id))
        #expect(item.title == "保留手动分类")
        #expect(item.categorySource == .manual)
        #expect(item.category == "other")
        #expect(item.classificationRequest == nil)
        #expect(!item.classificationForcesRequest)
        // D-46：v10 的放进来时间为空时按 createdAt 判断，旧条目不会因升级变成新条目
        #expect(item.addedAt == nil)
    }

    /// PRD-00 §13：重新打开已有的数据库时不重复迁移，数据保持不变。
    /// UP-06：装回旧版本时不打开新版本留下的数据库，里面的内容不动。
    /// 现在的迁移之后还有一个没执行的迁移，相当于用户装了新版本。
    private static var migratorWithPendingMigration: DatabaseMigrator {
        var migrator = AppDatabase.migrator
        migrator.registerMigration("pending") { _ in }
        return migrator
    }

    private static func backups(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    /// 只执行到旧版本的数据库，打开时有待执行的迁移。
    private static func makeOldDatabase(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try AppDatabase.migrator.migrate(queue, upTo: "v11")
        try queue.close()
    }

    private static func appliedMigrations(at url: URL) throws -> [String] {
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        defer { try? queue.close() }
        return try queue.read { try AppDatabase.migrator.appliedMigrations($0) }
    }

    @Test func backupKeepsTheDataBeforeMigrating() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backups = directory.appending(path: "backups")
        let database = try AppDatabase.open(at: directory.appending(path: "test.sqlite"))
        try database.insert(Item(zone: .library, kind: .text, title: "留下来"))
        let pool = try #require(database.writer as? DatabasePool)

        try AppDatabase.backUpBeforeMigrating(pool, migrator: Self.migratorWithPendingMigration, to: backups)

        let files = try Self.backups(in: backups)
        #expect(files.map(\.pathExtension) == ["sqlite"])
        let backup = try DatabaseQueue(path: files[0].path(percentEncoded: false))
        defer { try? backup.close() }
        let title = try backup.read { try String.fetchOne($0, sql: "SELECT title FROM item") }
        #expect(title == "留下来")
    }

    @Test func opensOldDatabaseAfterBackingItUp() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.sqlite")
        let backups = directory.appending(path: "backups")
        try Self.makeOldDatabase(at: url)

        _ = try AppDatabase.open(at: url, backups: backups)

        let files = try Self.backups(in: backups)
        #expect(files.count == 1)
        #expect(files[0].lastPathComponent.hasSuffix("-v11.sqlite"))
        #expect(try Self.appliedMigrations(at: files[0]).last == "v11")
        #expect(try Self.appliedMigrations(at: url).last != "v11")
    }

    @Test func doesNotBackUpWithoutPendingMigrations() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.sqlite")
        let backups = directory.appending(path: "backups")

        _ = try AppDatabase.open(at: url, backups: backups)  // 新建
        _ = try AppDatabase.open(at: url, backups: backups)  // 已经是最新

        #expect(!FileManager.default.fileExists(atPath: backups.path(percentEncoded: false)))
    }

    @Test func failedBackupLeavesTheDatabaseUnmigrated() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.sqlite")
        let backups = directory.appending(path: "backups")
        try Self.makeOldDatabase(at: url)
        try Data().write(to: backups)  // 这里是文件，建不了文件夹

        #expect(throws: (any Error).self) {
            try AppDatabase.open(at: url, backups: backups)
        }
        #expect(try Self.appliedMigrations(at: url).last == "v11")
    }

    @Test func keepsOnlyTheNewestBackups() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date.now
        for day in 1...5 {
            let file = directory.appending(path: "\(day).sqlite")
            try Data().write(to: file)
            try FileManager.default.setAttributes(
                [.creationDate: now.addingTimeInterval(TimeInterval(-day) * 86_400)],
                ofItemAtPath: file.path(percentEncoded: false))
        }

        AppDatabase.pruneBackups(in: directory, now: now)

        let names = try Self.backups(in: directory).map(\.lastPathComponent).sorted()
        #expect(names == ["1.sqlite", "2.sqlite", "3.sqlite"])
    }

    @Test func removesExpiredBackupsAndLeftovers() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date.now
        for (name, days) in [("recent.sqlite", 29.0), ("expired.sqlite", 31.0), ("half.sqlite.partial", 0.0)] {
            let file = directory.appending(path: name)
            try Data().write(to: file)
            try FileManager.default.setAttributes(
                [.creationDate: now.addingTimeInterval(-days * 86_400)],
                ofItemAtPath: file.path(percentEncoded: false))
        }

        AppDatabase.pruneBackups(in: directory, now: now)

        #expect(try Self.backups(in: directory).map(\.lastPathComponent) == ["recent.sqlite"])
    }

    @Test func refusesDatabaseFromNewerVersion() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.sqlite")
        let database = try AppDatabase.open(at: url)
        try database.insert(Item(zone: .library, kind: .text, title: "留下来"))
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('future')")
        }

        #expect(throws: AppDatabase.NewerVersionError.self) {
            try AppDatabase.open(at: url)
        }
        let count = try database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") }
        #expect(count == 1)
    }

    @Test func reopeningKeepsData() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.sqlite")

        let item = try AppDatabase.open(at: url).insert(Item(zone: .library, kind: .text, title: "留下来"))
        let reopened = try AppDatabase.open(at: url)

        let completedMigrations = try reopened.writer.read { db in
            try AppDatabase.migrator.hasCompletedMigrations(db)
        }

        #expect(try reopened.item(id: item.id)?.title == "留下来")
        #expect(completedMigrations)
    }

    /// CB-15、D-36：v5 数据升级不丢记录；手动敏感状态要持久保存，重启后去重仍尊重用户的选择。
    @Test func migrationAndReopeningPreserveSensitivityChoices() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.sqlite")
        let id = UUID()
        do {
            let queue = try DatabaseQueue(path: url.path())
            try AppDatabase.migrator.migrate(queue, upTo: "v5")
            try queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO item (id, zone, storage, kind, title, searchText, isSensitive, contentHash,
                            isPreviewOnly, createdAt, lastUsedAt, useCount, syncVersion)
                        VALUES (?, 'clipboard', 'copy', 'text', '保留原内容', '保留原内容', 0, 'same-content',
                            0, '2026-10-28 00:00:00', '2026-10-28 00:00:00', 0, 0)
                        """, arguments: [id])
            }
        }
        do {
            let migrated = try AppDatabase.open(at: url)
            let item = try #require(try migrated.item(id: id))
            #expect(item.title == "保留原内容")
            #expect(item.sensitivityOverride == nil)
            try migrated.setSensitive(false, for: [id])
        }

        let reopened = try AppDatabase.open(at: url)
        var incoming = Item(zone: .clipboard, kind: .text, title: "保留原内容")
        incoming.contentHash = "same-content"
        incoming.isSensitive = true
        let saved = try reopened.saveClipboardItem(incoming)

        #expect(saved.id == id)
        #expect(saved.sensitivityOverride == false)
        #expect(!saved.isSensitive)
    }
}
