import Core
import Foundation
import GRDB
import Testing

@testable import Storage

/// PRD-02 §9、§12，ST-50：文件操作与数据库失败、后台清理交错时，不丢原文件。
struct LibrarySafetyTests {
    private final class Fixture {
        let root: URL
        let files: URL
        let trash: URL
        let database: AppDatabase
        let store: ContentStore
        var library: Library { Library(database: database, store: store) }

        init() throws {
            root = URL.temporaryDirectory.appending(path: "wdrop-safety-\(UUID())").resolvingSymlinksInPath()
            files = root.appending(path: "Files")
            trash = root.appending(path: "Trash")
            for directory in [files, trash] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            database = try AppDatabase.inMemory()
            var store = ContentStore(paths: AppPaths(root: root.appending(path: "wdrop")))
            let trash = trash
            store.moveToTrash = { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: UUID().uuidString))
            }
            self.store = store
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ name: String, _ text: String) throws -> URL {
            let url = files.appending(path: name)
            try Data(text.utf8).write(to: url)
            return url
        }

        func failWrites(_ operation: String, when condition: String = "1") throws {
            try database.writer.write { db in
                try db.execute(
                    sql: """
                        CREATE TRIGGER fail_storage_write BEFORE \(operation) ON item WHEN \(condition)
                        BEGIN SELECT RAISE(ABORT, 'simulated database failure'); END
                        """)
            }
        }
    }

    private func text(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    private func wait(_ semaphore: DispatchSemaphore, seconds: Double = 10) async -> DispatchTimeoutResult {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: semaphore.wait(timeout: .now() + seconds))
            }
        }
    }

    /// 在独立系统线程上运行阻塞操作，避免信号量占满 Swift Concurrency 协作线程池。
    private func runOnThread<T: Sendable>(_ work: @escaping @Sendable () throws -> T) -> Task<T, any Error> {
        Task {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(with: Result { try work() })
                }
            }
        }
    }

    // MARK: - 数据库降级

    /// UP-05：文件操作进行中时，安装更新要等它结束。
    @Test func waitsForFileOperationsBeforeUpdating() throws {
        let fixture = try Fixture()
        let library = fixture.library
        let store = fixture.store
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finishedWaiting = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            store.withExclusiveAccess {
                started.signal()
                release.wait()
            }
        }
        started.wait()
        Thread.detachNewThread {
            library.waitForFileOperations()
            finishedWaiting.signal()
        }

        #expect(finishedWaiting.wait(timeout: .now() + 0.2) == .timedOut)
        release.signal()
        #expect(finishedWaiting.wait(timeout: .now() + 5) == .success)
    }

    @Test(arguments: [StorageMode.reference, .copy, .moved])
    func failedDatabaseOpenDisablesFileOperationsAndCleanup(storage: StorageMode) throws {
        let f = try Fixture()
        let saved = try f.library.addFiles([try f.file("saved.txt", "only copy")], to: .library, as: .moved)
        let incoming = try f.file("incoming.txt", "keep original")
        try f.store.paths.createDirectories()
        try Data("not a SQLite database".utf8).write(to: f.store.paths.database)

        // 与 AppServices 完全相同的打开和降级入口。
        let fallback = Library.open(at: f.store.paths)
        #expect(fallback.databaseError != nil)
        #expect(!fallback.isStorageAvailable)
        try fallback.cleanUp()
        #expect(f.store.contains(try #require(saved.blobHash)))
        #expect(try f.database.item(id: saved.id) != nil)
        #expect(throws: StorageError.databaseUnavailable) {
            try fallback.addFiles([incoming], to: .library, as: storage)
        }
        let reference = try f.library.addFiles([incoming], to: .shelf, as: .reference)
        #expect(throws: StorageError.databaseUnavailable) { try fallback.moveIntoLibrary(reference) }
        #expect(throws: StorageError.databaseUnavailable) { try fallback.pin(reference, convertsReferences: true) }
        #expect(try text(incoming) == "keep original")
    }

    @Test func successfulDatabaseOpenRetainsStoredFilesAcrossReopening() throws {
        let f = try Fixture()
        let first = Library.open(at: f.store.paths)
        #expect(first.isStorageAvailable)
        let saved = try first.addFiles([try f.file("saved.txt", "saved")], to: .library, as: .copy)

        let reopened = Library.open(at: f.store.paths)
        #expect(reopened.databaseError == nil)
        try reopened.cleanUp()
        let item = try #require(try reopened.database.item(id: saved.id))
        #expect(try text(reopened.filesForDrag(item)[0]) == "saved")
    }

    /// D-12：多出新分支的迁移时，调试版把数据库和内容库一起移到一旁；正式版继续使用原库，不清空数据。
    @Test func schemaMismatchPreservesDatabaseAndContent() throws {
        let f = try Fixture()
        let hash: String
        do {
            let first = Library.open(at: f.store.paths)
            let moved = try first.addFiles([try f.file("only.txt", "only copy")], to: .library, as: .moved)
            hash = try #require(moved.blobHash)
            // 模拟较新的分支留下的迁移
            try first.database.writer.write { db in
                try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')")
            }
        }

        let reopened = Library.open(at: f.store.paths)
        #expect(reopened.isStorageAvailable)
        #if DEBUG
            #expect(try reopened.database.items(in: .library).isEmpty)
        #endif
        try reopened.cleanUp()

        #if DEBUG
            let setAside = try FileManager.default.contentsOfDirectory(
                at: f.store.paths.setAside, includingPropertiesForKeys: nil)
            #expect(setAside.count == 1)
            let kept = try #require(setAside.first)
            #expect(
                FileManager.default.fileExists(atPath: kept.appending(path: "wdrop.sqlite").path(percentEncoded: false))
            )
            let blob = kept.appending(path: "blobs").appending(path: String(hash.prefix(2))).appending(path: hash)
            #expect(try text(blob) == "only copy")
            #expect(!reopened.store.contains(hash))
        #else
            #expect(!FileManager.default.fileExists(atPath: f.store.paths.setAside.path(percentEncoded: false)))
            #expect(try text(reopened.store.url(forHash: hash)) == "only copy")
            // 直接读取原数据库，确认重新打开和清理没有删除其中的文件记录。
            let original = try DatabaseQueue(path: f.store.paths.database.path(percentEncoded: false))
            let hashes = try original.read { db in
                try String.fetchAll(db, sql: "SELECT blobHash FROM item WHERE blobHash IS NOT NULL")
            }
            #expect(hashes == [hash])
        #endif
    }

    /// D-12：数据库已经移走、移动 blobs 时失败。重新启动时先把 blobs 移完，不能建出空数据库后把留在原处的内容清理掉。
    @Test func interruptedSetAsideFinishesBeforeOpening() throws {
        let f = try Fixture()
        let hash = try makeMismatchedLibrary(f)

        // D-12：调试版已写下迁移备份标记后退出，正式版也必须继续完成，不能只在 Debug 测试这条恢复路径。
        try FileManager.default.createDirectory(at: f.store.paths.setAside, withIntermediateDirectories: true)
        try Data("interrupted".utf8).write(to: f.store.paths.setAsideMarker)

        let blobs = f.store.paths.blobs
        #expect(throws: CocoaError.self) {
            try Library.finishSettingAside(f.store.paths) { source, destination in
                if source == blobs { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.moveItem(at: source, to: destination)
            }
        }
        #expect(FileManager.default.fileExists(atPath: f.store.paths.setAsideMarker.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: f.store.paths.database.path(percentEncoded: false)))
        #expect(f.store.contains(hash))

        // 重新启动
        let reopened = Library.open(at: f.store.paths)
        #expect(reopened.isStorageAvailable)
        #expect(try reopened.database.items(in: .library).isEmpty)
        try reopened.cleanUp()

        #expect(!FileManager.default.fileExists(atPath: f.store.paths.setAsideMarker.path(percentEncoded: false)))
        let kept = try #require(
            try FileManager.default.contentsOfDirectory(at: f.store.paths.setAside, includingPropertiesForKeys: nil)
                .first)
        #expect(
            FileManager.default.fileExists(atPath: kept.appending(path: "wdrop.sqlite").path(percentEncoded: false)))
        let blob = kept.appending(path: "blobs").appending(path: String(hash.prefix(2))).appending(path: hash)
        #expect(try text(blob) == "only copy")
    }

    /// D-12：标记还在、却一直移不完时，不打开磁盘上的数据库，也不清理内容库。
    @Test func unfinishedSetAsideKeepsStorageDisabled() throws {
        let f = try Fixture()
        let hash = try makeMismatchedLibrary(f)
        try FileManager.default.createDirectory(at: f.store.paths.setAside, withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: f.store.paths.setAsideMarker)
        // 目标文件夹的位置被一个文件占着，无法移动
        try Data().write(to: f.store.paths.setAside.appending(path: "blocked"))

        let fallback = Library.open(at: f.store.paths)
        #expect(!fallback.isStorageAvailable)
        try fallback.cleanUp()

        #expect(f.store.contains(hash))
        #expect(FileManager.default.fileExists(atPath: f.store.paths.database.path(percentEncoded: false)))
    }

    /// 磁盘上的库中有一个剪切进来的文件，数据库中多了一个代码不认识的迁移（较新的分支留下的）。返回文件的指纹。
    private func makeMismatchedLibrary(_ f: Fixture) throws -> String {
        let library = Library.open(at: f.store.paths)
        let moved = try library.addFiles([try f.file("only.txt", "only copy")], to: .library, as: .moved)
        try library.database.writer.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')")
        }
        return try #require(moved.blobHash)
    }

    @Test func matchingSchemaIsNotSetAside() throws {
        let f = try Fixture()
        do {
            let first = Library.open(at: f.store.paths)
            try first.addFiles([try f.file("saved.txt", "saved")], to: .library, as: .copy)
        }

        let reopened = Library.open(at: f.store.paths)
        #expect(try reopened.database.items(in: .library).count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.store.paths.setAside.path(percentEncoded: false)))
    }

    // MARK: - 剪切中途退出

    /// PRD-02 §9：丢弃进程内的恢复信息，使用重新打开的数据库和全新 ContentStore 做启动清理。
    @Test(arguments: [false, true])
    func interruptedMoveSurvivesRestart(databaseCommitted: Bool) throws {
        let f = try Fixture()
        try f.store.paths.createDirectories()
        let database = try AppDatabase.open(at: f.store.paths.database)
        let source = try f.file("only-copy.txt", "original survives a crash")
        let pending = try f.store.prepareMove(of: source)
        if databaseCommitted {
            var item = Item(zone: .library, storage: .moved, kind: .file, title: source.lastPathComponent)
            item.blobHash = pending.hash
            item.originalPath = source.path
            try database.insert(item)
        }
        var restartedStore = ContentStore(paths: f.store.paths)
        restartedStore.moveToTrash = f.store.moveToTrash
        let restarted = Library(database: try AppDatabase.open(at: f.store.paths.database), store: restartedStore)
        try restarted.cleanUp()

        let trash = try FileManager.default.contentsOfDirectory(at: f.trash, includingPropertiesForKeys: nil)
        #expect(trash.isEmpty)
        if databaseCommitted {
            #expect(restartedStore.contains(pending.hash))
            #expect(try text(restartedStore.url(forHash: pending.hash)) == "original survives a crash")
            #expect(!FileManager.default.fileExists(atPath: source.path))
        } else {
            // PRD-02 §9 第 6 步：没有登记的剪切放回原处，就像这次剪切没有发生
            #expect(!restartedStore.contains(pending.hash))
            #expect(try text(source) == "original survives a crash")
        }
    }

    /// 原位置用不了时，按原来的文件名移到废纸篓，用户认得出来。
    @Test func interruptedMoveGoesToTheTrashUnderItsOriginalName() throws {
        let f = try Fixture()
        let pending = try f.store.prepareMove(of: try f.file("合同.pdf", "signed"))
        // 原目录的位置被一个文件占用，放不回去
        try FileManager.default.removeItem(at: f.files)
        try Data("occupied".utf8).write(to: f.files)
        let names = Names()
        var restarted = ContentStore(paths: f.store.paths)
        let trash = f.trash
        restarted.moveToTrash = { url in
            names.append(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: trash.appending(path: UUID().uuidString))
        }
        try restarted.removeUnusedContent(keeping: [])

        #expect(names.values == ["合同.pdf"])
        #expect(!restarted.contains(pending.hash))
        let trashed = try FileManager.default.contentsOfDirectory(at: f.trash, includingPropertiesForKeys: nil)
        #expect(try text(#require(trashed.first)) == "signed")
    }

    private final class Names: @unchecked Sendable {
        private(set) var values: [String] = []
        func append(_ name: String) { values.append(name) }
    }

    @Test func interruptedMoveRemainsProtectedWhenTrashFails() throws {
        let f = try Fixture()
        let pending = try f.store.prepareMove(of: try f.file("only.txt", "keep original"))
        // 原目录被占用，只能移到废纸篓
        try FileManager.default.removeItem(at: f.files)
        try Data("occupied".utf8).write(to: f.files)
        var failingStore = ContentStore(paths: f.store.paths)
        failingStore.moveToTrash = { _ in throw StorageError.parentNotWritable }
        #expect(throws: StorageError.parentNotWritable) {
            try failingStore.removeUnusedContent(keeping: [])
        }
        #expect(try text(failingStore.url(forHash: pending.hash)) == "keep original")
        // 再次启动时仍有保护标记，恢复正常后只进废纸篓。
        var recovered = ContentStore(paths: f.store.paths)
        recovered.moveToTrash = f.store.moveToTrash
        try recovered.removeUnusedContent(keeping: [])
        let trash = try FileManager.default.contentsOfDirectory(at: f.trash, includingPropertiesForKeys: nil)
        #expect(try text(#require(trash.first)) == "keep original")
    }

    // MARK: - 整堆放回失败

    @Test(arguments: [false, true])
    func failedPutBackCanBeRetried(failsDatabaseDelete: Bool) throws {
        let f = try Fixture()
        let parent = f.files.appending(path: "subdir")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let a = try f.file("a.txt", "first")
        let b = try f.file("subdir/b.txt", "second")
        let stack = try f.library.addFiles([a, b], to: .library, as: .moved)
        let children = try f.database.files(in: stack)
        if failsDatabaseDelete {
            try f.failWrites("DELETE")
        } else {
            try FileManager.default.removeItem(at: parent)
            try Data("occupied parent".utf8).write(to: parent)
        }
        #expect(throws: (any Error).self) { try f.library.putBack(stack) }
        #expect(try f.database.item(id: stack.id) != nil)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        for child in children { #expect(f.store.contains(try #require(child.blobHash))) }
        if failsDatabaseDelete {
            try f.database.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_storage_write") }
        } else {
            #expect(try text(parent) == "occupied parent")
            try FileManager.default.removeItem(at: parent)
        }
        #expect(try f.library.putBack(stack) == [a, b])
        #expect(try text(a) == "first")
        #expect(try text(b) == "second")
        #expect(try f.database.item(id: stack.id) == nil)
    }

    @Test func putBackKeepsContentSharedByAnotherItem() throws {
        let f = try Fixture()
        let first = try f.library.addFiles([try f.file("a.txt", "same")], to: .library, as: .moved)
        let second = try f.library.addFiles([try f.file("b.txt", "same")], to: .library, as: .moved)
        _ = try f.library.putBack(first)
        #expect(try text(f.library.filesForDrag(second)[0]) == "same")
        _ = try f.library.putBack(second)
        #expect(try text(f.files.appending(path: "a.txt")) == "same")
        #expect(try text(f.files.appending(path: "b.txt")) == "same")
    }

    // MARK: - 导入和后台清理

    @Test(arguments: [false, true])
    func cleanupWaitsUntilTheWholeMoveIsRegistered(convertsReferences: Bool) async throws {
        let f = try Fixture()
        let a = try f.file("a.txt", "first unique file")
        let b = try f.file("b.txt", "second unique file")
        let original = convertsReferences ? try f.library.addFiles([a, b], to: .shelf, as: .reference) : nil
        let paused = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let cleanupStarted = DispatchSemaphore(value: 0)
        let cleanupFinished = DispatchSemaphore(value: 0)
        var store = f.store
        store.isOnLibraryVolume = { url, _ in
            if url.lastPathComponent == "b.txt" {
                paused.signal()
                guard resume.wait(timeout: .now() + 15) == .success else { throw StorageError.notFound }
            }
            return true
        }
        let importing = Library(database: f.database, store: store)
        let cleaner = f.library
        let importTask = runOnThread {
            if let original {
                try importing.moveIntoLibrary(original)
                return try #require(try importing.database.item(id: original.id))
            }
            return try importing.addFiles([a, b], to: .library, as: .moved)
        }
        defer { resume.signal() }
        #expect(await wait(paused) == .success)
        let cleanupTask = runOnThread {
            cleanupStarted.signal()
            defer { cleanupFinished.signal() }
            try cleaner.cleanUp()
        }
        #expect(await wait(cleanupStarted) == .success)
        // 已开始的清理必须等第 2 个文件及数据库提交；不能删掉第 1 个未登记的 blob。
        #expect(await wait(cleanupFinished, seconds: 0.1) == .timedOut)
        resume.signal()
        let stack = try await importTask.value
        try await cleanupTask.value

        let files = try f.database.files(in: stack)
        #expect(files.count == 2)
        for file in files { #expect(f.store.contains(try #require(file.blobHash))) }
        #expect(try f.library.filesForDrag(stack).map { try text($0) } == ["first unique file", "second unique file"])
    }

    @Test func delayedHealthCheckDoesNotOverwriteConvertedStorage() throws {
        let f = try Fixture()
        let reference = try f.library.addFiles([try f.file("a.txt", "original")], to: .shelf, as: .reference)
        try f.library.moveIntoLibrary(reference)

        #expect(try f.library.checkHealth(of: reference) == nil)
        try f.library.cleanUp()
        let moved = try #require(try f.database.item(id: reference.id))
        #expect(moved.storage == .moved)
        #expect(try text(f.library.filesForDrag(moved)[0]) == "original")
    }

    @Test func healthCheckDoesNotWaitForFileOperations() async throws {
        let f = try Fixture()
        let item = try f.library.addFiles([try f.file("a.txt", "a")], to: .library, as: .reference)
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let store = f.store
        let library = f.library
        let operation = runOnThread {
            store.withExclusiveAccess {
                locked.signal()
                _ = release.wait(timeout: .now() + 15)
            }
        }
        defer { release.signal() }
        #expect(await wait(locked) == .success)
        let check = runOnThread {
            defer { finished.signal() }
            return try library.checkHealth(of: item)
        }
        #expect(await wait(finished, seconds: 2) == .success)
        release.signal()
        #expect(try await check.value == .ok)
        try await operation.value
    }

    @Test func healthResultCannotOverwriteConversionOrRelocation() throws {
        let f = try Fixture()
        let item = try f.library.addFiles([try f.file("a.txt", "a")], to: .library, as: .reference)
        var checked = item
        checked.health = .missing
        let replacement = try f.file("replacement.txt", "replacement")
        try f.library.relocate(item, to: replacement)
        _ = try f.database.updateReferenceHealth(checked, checkedFrom: item)
        let relocated = try #require(try f.database.item(id: item.id))
        #expect(relocated.health == .ok)
        #expect(relocated.lastKnownPath == replacement.path)
        try f.library.moveIntoLibrary(relocated)
        let moved = try f.database.item(id: item.id)
        #expect(try f.database.updateReferenceHealth(checked, checkedFrom: relocated) == nil)
        #expect(try f.database.item(id: item.id) == moved)
    }

    @Test func healthResultPreservesConcurrentDeletionAndUsage() throws {
        let f = try Fixture()
        let item = try f.library.addFiles([try f.file("a.txt", "a")], to: .library, as: .reference)
        var checked = item
        checked.health = .missing
        try f.database.markUsed(item.id, movesToFront: false)
        try f.database.markDeleted([item.id])
        _ = try f.database.updateReferenceHealth(checked, checkedFrom: item)
        let current = try #require(try f.database.item(id: item.id))
        #expect(current.health == .missing)
        #expect(current.deletedAt != nil)
        #expect(current.useCount == 1)
    }

    // MARK: - 去重后的失败回滚

    @Test(arguments: [false, true])
    func failedMovePreservesSharedBlobAndEachOriginal(convertsReferences: Bool) throws {
        let f = try Fixture()
        let saved = try f.library.addFiles([try f.file("saved.txt", "same")], to: .library, as: .moved)
        let duplicate = try f.file("duplicate.txt", "same")
        let modified = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: duplicate.path)
        let missing = try f.file("missing.txt", "missing")
        let stack = convertsReferences ? try f.library.addFiles([duplicate, missing], to: .shelf, as: .reference) : nil
        try FileManager.default.removeItem(at: missing)

        #expect(throws: StorageError.notFound) {
            if let stack {
                try f.library.moveIntoLibrary(stack)
            } else {
                try f.library.addFiles([duplicate, missing], to: .library, as: .moved)
            }
        }
        try f.library.cleanUp()
        #expect(try text(f.library.filesForDrag(saved)[0]) == "same")
        #expect(try text(duplicate) == "same")
        #expect(
            try duplicate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified)
        if let stack {
            #expect(try f.database.files(in: stack).allSatisfy { $0.storage == .reference })
        }
    }

    @Test func rollbackRestoresMultipleNewFilesWithIdenticalContent() throws {
        let f = try Fixture()
        let a = try f.file("a.txt", "same")
        let b = try f.file("b.txt", "same")
        #expect(throws: StorageError.notFound) {
            try f.library.addFiles([a, b, f.files.appending(path: "missing")], to: .library, as: .moved)
        }
        try f.library.cleanUp()
        #expect(try text(a) == "same")
        #expect(try text(b) == "same")
        #expect(try f.database.items(in: .library).isEmpty)
    }

    // MARK: - 数据库写入失败

    @Test(arguments: [false, true], [false, true])
    func failedInsertRestoresEveryMovedFile(isStack: Bool, crossesVolumes: Bool) throws {
        let f = try Fixture()
        let urls = try (isStack ? ["a.txt", "b.txt"] : ["a.txt"]).map { try f.file($0, $0) }
        var store = f.store
        store.isOnLibraryVolume = { _, _ in !crossesVolumes }
        let library = Library(database: f.database, store: store)
        try f.failWrites("INSERT", when: isStack ? "NEW.title = 'b.txt'" : "1")

        #expect(throws: (any Error).self) { try library.addFiles(urls, to: .library, as: .moved) }
        #expect(try f.database.items(in: .library).isEmpty)
        try library.cleanUp()
        for url in urls { #expect(try text(url) == url.lastPathComponent) }
    }

    @Test(arguments: ["a.txt", "b.txt", "a.txt, b.txt"])
    func failedConversionUpdateRollsBackTheWholeStack(failingTitle: String) throws {
        let f = try Fixture()
        let urls = try ["a.txt", "b.txt"].map { try f.file($0, $0) }
        let stack = try f.library.addFiles(urls, to: .shelf, as: .reference)
        let originalStack = try #require(try f.database.item(id: stack.id))
        let originalFiles = try f.database.files(in: stack)
        try f.failWrites("UPDATE", when: "NEW.title = '\(failingTitle)'")

        #expect(throws: (any Error).self) { try f.library.moveIntoLibrary(stack) }
        #expect(try f.database.item(id: stack.id) == originalStack)
        #expect(try f.database.files(in: stack) == originalFiles)
        try f.library.cleanUp()
        for url in urls { #expect(try text(url) == url.lastPathComponent) }
    }

    // MARK: - 符号链接的实际原路径

    @Test(arguments: [false, true])
    func cuttingASymbolicLinkRestoresItsActualTarget(convertsReference: Bool) throws {
        let f = try Fixture()
        let target = try f.file("target.txt", "target contents")
        let link = f.files.appending(path: "link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        var item = try f.library.addFiles([link], to: .shelf, as: convertsReference ? .reference : .moved)
        if convertsReference {
            try f.library.moveIntoLibrary(item)
            item = try #require(try f.database.item(id: item.id))
        }
        #expect(item.originalPath == target.path)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try f.library.putBack(item) == [target])
        #expect(try text(target) == "target contents")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    }
}
