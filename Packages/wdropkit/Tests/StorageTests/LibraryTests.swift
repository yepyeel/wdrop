import Core
import Foundation
import Testing

@testable import Storage

/// 暂存与库的文件操作（PRD-02 §14 验收标准）。每个测试使用自己的临时目录，不动真实的废纸篓。
final class LibraryTests {
    private let root: URL
    private let files: URL
    private let trash: URL
    private var library: Library

    init() throws {
        root = URL.temporaryDirectory.appending(path: "wdrop-library-\(UUID())", directoryHint: .isDirectory)
        files = root.appending(path: "Files", directoryHint: .isDirectory)
        trash = root.appending(path: "Trash", directoryHint: .isDirectory)
        for directory in [files, trash] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var store = ContentStore(paths: AppPaths(root: root.appending(path: "wdrop", directoryHint: .isDirectory)))
        let trash = trash
        store.moveToTrash = { url in
            try FileManager.default.moveItem(at: url, to: trash.appending(path: UUID().uuidString))
        }
        library = Library(database: try AppDatabase.inMemory(), store: store)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private var database: AppDatabase { library.database }

    private func makeFile(_ name: String, _ contents: String = "content") throws -> URL {
        let url = files.appending(path: name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    private func contents(of url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    // MARK: - 放进来

    /// PRD-02 §14：放入暂存的文件默认是引用；原文件改名后仍能找到。
    @Test func referenceFollowsARenamedFile() throws {
        let source = try makeFile("报告.pdf")
        let item = try library.addFiles([source], to: .shelf, as: .reference, sourceAppName: "访达")

        let renamed = files.appending(path: "报告-终稿.pdf")
        try FileManager.default.moveItem(at: source, to: renamed)

        #expect(item.zone == .shelf && item.storage == .reference && item.kind == .pdf)
        #expect(try library.checkHealth(of: item) == .ok)
        let updated = try #require(try database.item(id: item.id))
        #expect(
            updated.lastKnownPath.map { URL(filePath: $0).resolvingSymlinksInPath() }
                == renamed.resolvingSymlinksInPath())
        #expect(try library.filesForDrag(updated).map(\.lastPathComponent) == ["报告-终稿.pdf"])
    }

    @Test func copyKeepsTheOriginal() throws {
        let source = try makeFile("合同.pdf", "contract")

        let item = try library.addFiles([source], to: .library, as: .copy)

        #expect(exists(source))
        #expect(item.blobHash != nil && item.byteSize == 8)
        #expect(library.store.contains(item.blobHash!))
    }

    /// D-09：剪切的文件一律放进库，不参与暂存的自动清理。
    @Test func movedFilesAlwaysGoToTheLibrary() throws {
        let source = try makeFile("身份证.pdf")

        let item = try library.addFiles([source], to: .shelf, as: .moved)

        #expect(item.zone == .library)
        #expect(!exists(source))
        #expect(item.originalPath == source.path(percentEncoded: false))
    }

    /// ST-05：一次拖入多个文件形成一个堆。
    @Test func severalFilesBecomeAStack() throws {
        let urls = try ["a.png", "b.png"].map { try makeFile($0, $0) }

        let stack = try library.addFiles(urls, to: .shelf, as: .copy)

        #expect(stack.isStack && stack.kind == .image && stack.byteSize == 10)
        #expect(try database.items(in: .shelf).map(\.id) == [stack.id])
        #expect(try database.files(in: stack).map(\.title) == ["a.png", "b.png"])
    }

    /// 任一个文件失败时，已经剪切进来的文件放回原处。
    @Test func failedDropPutsMovedFilesBack() throws {
        let moved = try makeFile("a.txt", "a")
        let missing = files.appending(path: "不存在.txt")

        #expect(throws: StorageError.notFound) {
            try library.addFiles([moved, missing], to: .library, as: .moved)
        }
        #expect(try contents(of: moved) == "a")
        #expect(try database.items(in: .library).isEmpty)
    }

    // MARK: - 拖出和取出

    /// ST-32、D-12：会话只接收了一部分时，未交付的剪切内容在 outbox 到期后仍留在库中。
    @Test func takeOutOnlyRemovesItemsWhoseFilesWereMoved() throws {
        let first = try library.addFiles([makeFile("first.txt", "first")], to: .library, as: .moved)
        let second = try library.addFiles([makeFile("second.txt", "second")], to: .library, as: .moved)
        let exports = try [first, second].map { try library.prepareFileDrag($0) }
        let received = files.appending(path: "received.txt")
        try FileManager.default.moveItem(at: exports[0].urls[0], to: received)

        #expect(try library.takeOut(exports) == [first.id])
        try library.cleanUp(now: .now.addingTimeInterval(25 * 3_600))

        #expect(try database.item(id: first.id) == nil)
        #expect(try database.item(id: second.id) != nil)
        #expect(!exists(exports[1].urls[0]))
        #expect(try contents(of: library.store.url(forHash: second.blobHash!)) == "second")
        #expect(try contents(of: received) == "first")
    }

    @Test func partiallyReceivedStackKeepsEveryLibraryFile() throws {
        let stack = try library.addFiles(
            [makeFile("a.txt", "a"), makeFile("b.txt", "b")], to: .library, as: .moved)
        let exported = try library.prepareFileDrag(stack)
        let members = try database.files(in: stack)
        try FileManager.default.moveItem(at: exported.urls[0], to: files.appending(path: "received-a.txt"))

        #expect(try library.takeOut([exported]).isEmpty)
        try library.cleanUp(now: .now.addingTimeInterval(25 * 3_600))

        #expect(try database.item(id: stack.id) != nil)
        #expect(try database.files(in: stack).count == 2)
        for member in members { #expect(library.store.contains(member.blobHash!)) }
    }

    @Test func fullyReceivedStackCanBeTakenOut() throws {
        let stack = try library.addFiles(
            [makeFile("a.txt", "a"), makeFile("b.txt", "b")], to: .library, as: .moved)
        let exported = try library.prepareFileDrag(stack)
        for url in exported.urls {
            try FileManager.default.moveItem(at: url, to: files.appending(path: url.lastPathComponent))
        }

        #expect(try library.takeOut([exported]) == [stack.id])
        #expect(try database.item(id: stack.id) == nil)
        #expect(try database.files(in: stack).isEmpty)
        #expect(try library.takeOut([exported]).isEmpty)
        try library.cleanUp()
        #expect(try contents(of: files.appending(path: "a.txt")) == "a")
        #expect(try contents(of: files.appending(path: "b.txt")) == "b")
    }

    @Test func stackWithSkippedReferencesCannotBeTakenOut() throws {
        let a = try makeFile("a.txt", "a")
        let b = try makeFile("b.txt", "b")
        let stack = try library.addFiles([a, b], to: .library, as: .reference)
        try FileManager.default.removeItem(at: b)
        let exported = try library.prepareFileDrag(stack)
        #expect(exported.urls.count == 1)
        try FileManager.default.moveItem(at: a, to: files.appending(path: "received-a.txt"))

        #expect(try library.takeOut([exported]).isEmpty)
        #expect(try database.files(in: stack).count == 2)
    }

    @Test func expiredExportsAreNotEvidenceOfDelivery() throws {
        let item = try library.addFiles([makeFile("a.txt", "a")], to: .library, as: .moved)
        let exported = try library.prepareFileDrag(item)
        try library.cleanUp(now: .now.addingTimeInterval(25 * 3_600))

        #expect(try library.takeOut([exported]).isEmpty)
        #expect(try database.item(id: item.id) != nil)
        #expect(try contents(of: library.store.url(forHash: item.blobHash!)) == "a")
    }

    @Test func clipboardContentRequiresAnActuallyMovedExport() throws {
        let image = try database.insert(
            Item(zone: .library, kind: .image, title: "image"),
            representations: [.init(itemIndex: 0, type: "public.png", data: Data("image".utf8))])
        let text = try database.insert(Item(zone: .library, kind: .text, title: "text", searchText: "text"))
        let url = try library.store.exportForDrag(Data("image".utf8), named: "image.png")
        let exports = [Library.DragExport(item: image, urls: [url]), Library.DragExport(item: text, urls: [])]

        #expect(try library.takeOut(exports).isEmpty)
        try FileManager.default.moveItem(at: url, to: files.appending(path: "received.png"))
        #expect(try library.takeOut(exports) == [image.id])
        #expect(try database.item(id: text.id) != nil)
    }

    @Test func takeOutRechecksTheCurrentZoneAndStackMembers() throws {
        let item = try library.addFiles([makeFile("a.txt", "a")], to: .library, as: .copy)
        let exported = try library.prepareFileDrag(item)
        try FileManager.default.moveItem(at: exported.urls[0], to: files.appending(path: "received.txt"))
        try database.move([item.id], to: .shelf)

        #expect(try library.takeOut([exported]).isEmpty)
        #expect(try database.item(id: item.id) != nil)

        let stack = try library.addFiles(
            [makeFile("b.txt", "b"), makeFile("c.txt", "c")], to: .library, as: .copy)
        let stackExport = try library.prepareFileDrag(stack)
        for url in stackExport.urls {
            try FileManager.default.moveItem(at: url, to: files.appending(path: "received-" + url.lastPathComponent))
        }
        var added = Item(zone: .library, kind: .text, title: "new member")
        added.parentRowID = stack.rowID
        try database.insert(added)
        #expect(try library.takeOut([stackExport]).isEmpty)
        #expect(try database.files(in: stack).count == 3)
    }

    // MARK: - 钉住和转换

    /// PRD-02 §14：钉住引用条目后删除原文件，库中的条目仍能拖出。
    // MARK: - 钉住后的顺序（D-90）

    private static func date(_ hours: Double) -> Date {
        Date(timeIntervalSince1970: 1_793_000_000 + hours * 3_600)
    }

    private func copied(_ title: String, hours: Double, zone: Zone = .clipboard) throws -> Item {
        let item = try database.insert(Item(zone: zone, kind: .text, title: title, createdAt: Self.date(hours)))
        return try #require(try database.item(id: item.id))
    }

    /// 库按加入的时间排序，不按复制的时间：先复制、后钉住的排在前面。
    @Test func pinnedItemsAreOrderedByWhenTheyEnteredTheLibrary() throws {
        let older = try copied("older", hours: 1)
        let newer = try copied("newer", hours: 2)

        try database.move([newer.id], to: .library, at: Self.date(10))
        try database.move([older.id], to: .library, at: Self.date(11))

        #expect(try database.items(in: .library).map(\.title) == ["older", "newer"])
        // D-46：放进 wdrop 的时间不变，开启智能分类之前的条目不会因为钉住就被自动发送
        let pinned = try #require(try database.item(id: older.id))
        #expect(pinned.createdAt == Self.date(11) && pinned.addedAt == Self.date(1))
    }

    @Test func movingWithinTheLibraryKeepsTheTime() throws {
        let item = try copied("kept", hours: 1, zone: .library)

        try database.move([item.id], to: .library, at: Self.date(10))

        #expect(try database.item(id: item.id) == item)
    }

    /// 转为副本的引用走的是另一条路径，时间规则相同。
    @Test func pinningAReferenceAlsoUsesThePinTime() throws {
        let source = try makeFile("pinned.txt")
        let item = try library.addFiles([source], to: .shelf, as: .reference, at: Self.date(1))

        #expect(try library.pin(item, convertsReferences: true))

        let pinned = try #require(try database.item(id: item.id))
        #expect(pinned.zone == .library && pinned.storage == .copy)
        #expect(pinned.createdAt > Self.date(1) && pinned.addedAt == Self.date(1))
    }

    /// CB-33：撤销后回到原来的位置，保留期限也按原来的时间算。
    @Test func undoingAPinRestoresTheOriginalTimes() throws {
        let item = try copied("undone", hours: 1)
        try database.markUsed(item.id, at: Self.date(2), movesToFront: true)
        let snapshot = try #require(try database.item(id: item.id))
        try database.move([item.id], to: .library, at: Self.date(10))

        try database.undoPinning([snapshot], memberships: [])

        #expect(try database.item(id: item.id) == snapshot)
    }

    @Test func pinningAStackLeavesItsFilesTimesAlone() throws {
        let stack = try database.insert(
            Item(zone: .clipboard, kind: .file, title: "a, b", createdAt: Self.date(1)),
            files: [Item(zone: .clipboard, kind: .file, title: "a", createdAt: Self.date(1))])
        let file = try #require(try database.files(in: stack).first)

        try database.move([stack.id], to: .library, at: Self.date(10))

        #expect(try database.item(id: stack.id)?.createdAt == Self.date(10))
        #expect(try database.item(id: file.id)?.createdAt == file.createdAt)
    }

    @Test func pinningConvertsAReferenceToACopy() throws {
        let source = try makeFile("海报.png", "poster")
        let item = try library.addFiles([source], to: .shelf, as: .reference)

        #expect(try library.pin(item, convertsReferences: true))
        try FileManager.default.removeItem(at: source)

        let pinned = try #require(try database.item(id: item.id))
        #expect(pinned.zone == .library && pinned.storage == .copy)
        let exported = try library.filesForDrag(pinned)
        #expect(try exported.map { try contents(of: $0) } == ["poster"])
    }

    @Test func pinningKeepsAReferenceWhoseFileIsGone() throws {
        let source = try makeFile("a.txt")
        let item = try library.addFiles([source], to: .shelf, as: .reference)
        try FileManager.default.removeItem(at: source)

        #expect(try !library.pin(item, convertsReferences: true))
        #expect(try database.item(id: item.id)?.storage == .reference)
        #expect(try database.item(id: item.id)?.zone == .library)
    }

    @Test func pinningAStackConvertsEveryFile() throws {
        let urls = try ["a.txt", "b.txt"].map { try makeFile($0, $0) }
        let stack = try library.addFiles(urls, to: .shelf, as: .reference)

        try library.pin(stack, convertsReferences: true)

        #expect(try database.item(id: stack.id)?.storage == .copy)
        #expect(try database.files(in: stack).allSatisfy { $0.storage == .copy && $0.zone == .library })
    }

    /// ST-21：大文件且无法克隆时，钉住前先询问。
    @Test func largeFilesOnAnotherDiskNeedConfirmation() throws {
        let item = try library.addFiles([try makeFile("视频.mov", "0123456789")], to: .shelf, as: .reference)

        #expect(library.sizeNeedingConfirmation(for: item, threshold: 1) == nil)
        library = Library(
            database: database,
            store: { () -> ContentStore in
                var store = library.store
                store.isOnLibraryVolume = { _, _ in false }
                return store
            }())
        #expect(library.sizeNeedingConfirmation(for: item, threshold: 1) != nil)
        #expect(library.sizeNeedingConfirmation(for: item, threshold: 1 << 40) == nil)
    }

    /// PRD-02 §14：剪切后放回原处，文件回到原位置，内容不变。
    @Test func putBackRestoresTheFileAndRemovesTheItem() throws {
        let source = try makeFile("a.txt", "moved")
        let item = try library.addFiles([source], to: .library, as: .moved)

        let restored = try library.putBack(item)

        #expect(restored == [source])
        #expect(try contents(of: source) == "moved")
        #expect(try database.item(id: item.id) == nil)
        #expect(!library.store.contains(item.blobHash!))
    }

    @Test func moveIntoLibraryMovesTheOriginal() throws {
        let source = try makeFile("a.txt", "a")
        let item = try library.addFiles([source], to: .shelf, as: .reference)

        try library.moveIntoLibrary(item)

        let moved = try #require(try database.item(id: item.id))
        #expect(moved.storage == .moved && moved.zone == .library)
        #expect(!exists(source))
        // 原文件已经不在了，只能比较它所在的目录（展开 /var 这样的符号链接）和文件名
        let original = try #require(moved.originalPath.map { URL(filePath: $0) })
        #expect(original.lastPathComponent == source.lastPathComponent)
        #expect(
            original.deletingLastPathComponent().resolvingSymlinksInPath()
                == source.deletingLastPathComponent().resolvingSymlinksInPath())
    }

    // MARK: - 拖出

    /// D-11：拖出副本时交出导出的文件，不交出库中的路径。
    @Test func copiesAreExportedForDragging() throws {
        let item = try library.addFiles([try makeFile("a.txt")], to: .library, as: .copy)

        let urls = try library.filesForDrag(item)

        #expect(urls.count == 1)
        #expect(urls[0].path(percentEncoded: false).hasPrefix(library.store.paths.outbox.path(percentEncoded: false)))
        #expect(urls[0].lastPathComponent == "a.txt")
    }

    /// ST-25：重命名后导出使用新名称，补上原文件的扩展名。
    @Test func renamedCopiesAreExportedWithTheNewName() throws {
        let item = try library.addFiles([try makeFile("IMG_0001.png")], to: .library, as: .copy)
        try database.rename(item.id, to: "旅行照片")
        let renamed = try #require(try database.item(id: item.id))

        #expect(try library.filesForDrag(renamed).map(\.lastPathComponent) == ["旅行照片.png"])
        let exported = try library.export(renamed, to: files)
        #expect(exported.map(\.lastPathComponent) == ["旅行照片.png"])
    }

    /// ST-25：引用的原文件被改名后，用户起的名称不变，位置照常跟踪。
    @Test func renamedReferencesKeepTheirNameWhenTheFileMoves() throws {
        let source = try makeFile("a.txt")
        let item = try library.addFiles([source], to: .library, as: .reference)
        try database.rename(item.id, to: "合同")
        let moved = files.appending(path: "b.txt")
        try FileManager.default.moveItem(at: source, to: moved)

        #expect(try library.checkHealth(of: item) == .ok)
        let checked = try #require(try database.item(id: item.id))
        #expect(checked.title == "合同")
        #expect(checked.lastKnownPath.map { URL(filePath: $0).lastPathComponent } == "b.txt")
    }

    // MARK: - 引用健康

    @Test func deletedOriginalIsMissing() throws {
        let source = try makeFile("a.txt")
        let item = try library.addFiles([source], to: .library, as: .reference)
        try FileManager.default.removeItem(at: source)

        #expect(try library.checkHealth(of: item) == .missing)
        #expect(throws: StorageError.notFound) {
            try library.filesForDrag(item)
        }
    }

    /// PRD-02 §14：引用的磁盘没有连接时显示为「暂不可用」。
    @Test func fileOnADisconnectedDiskIsUnavailable() throws {
        var item = Item(zone: .library, storage: .reference, kind: .file, title: "a.txt")
        item.lastKnownPath = "/Volumes/wdrop-不存在的磁盘-\(UUID())/a.txt"
        item = try database.insert(item)

        #expect(try library.checkHealth(of: item) == .unavailable)
    }

    // MARK: - 清理

    @Test func cleanUpRemovesIdleShelfItemsExpiredDeletionsAndUnusedContent() throws {
        let now = Date.now
        var idle = try library.addFiles([try makeFile("idle.txt", "idle")], to: .shelf, as: .copy)
        idle.lastUsedAt = now.addingTimeInterval(-4 * 86_400)
        try database.update(idle)
        let recent = try library.addFiles([try makeFile("recent.txt", "recent")], to: .shelf, as: .copy)
        let expired = try library.addFiles([try makeFile("old.txt", "old")], to: .library, as: .copy)
        try database.markDeleted([expired.id], at: now.addingTimeInterval(-31 * 86_400))
        let deleted = try library.addFiles([try makeFile("deleted.txt", "deleted")], to: .library, as: .copy)
        try database.markDeleted([deleted.id], at: now.addingTimeInterval(-86_400))

        try library.cleanUp(now: now)

        #expect(try database.item(id: idle.id) == nil)
        #expect(!library.store.contains(idle.blobHash!))
        #expect(try database.item(id: recent.id) != nil)
        #expect(try database.item(id: expired.id) == nil)
        #expect(!library.store.contains(expired.blobHash!))
        // 还在「最近删除」中的条目可以恢复，内容要留着
        #expect(library.store.contains(deleted.blobHash!))
    }

    // MARK: - 存储空间（ST-53）

    /// U-08、ST-31、PRD-05 §135：清缓存立即移除缩略图并保留有效导出路径；过期导出会被回收，库中原件不受影响。
    @Test func clearCacheEmptiesThumbnailsKeepsActiveExportsAndRemovesExpiredExports() throws {
        let paths = library.store.paths
        try paths.createDirectories()
        let saved = try library.addFiles([makeFile("saved.txt", "only copy")], to: .library, as: .moved)
        let activeExport = try library.prepareFileDrag(saved)
        let activeURL = try #require(activeExport.urls.first)
        try Data(repeating: 1, count: 4_096).write(to: paths.thumbnails.appending(path: ".thumbnail"))

        let usageBefore = library.diskUsage()
        #expect(usageBefore.cache > 0)
        #expect(usageBefore.clearableCache > 0)
        #expect(usageBefore.clearableCache < usageBefore.cache)

        // 清理当前缓存：清空缩略图，但仍处于 24 小时有效期内的导出 URL 必须保持可读。
        try library.clearCache()

        #expect(
            try FileManager.default.contentsOfDirectory(at: paths.thumbnails, includingPropertiesForKeys: nil).isEmpty)
        #expect(FileManager.default.fileExists(atPath: activeURL.path(percentEncoded: false)))
        #expect(try contents(of: activeURL) == "only copy")
        #expect(library.diskUsage().clearableCache == 0)

        // 超过导出保留期后，再次清理应回收已过期导出，同时库中原件仍可重新导出。
        let future = Date.now.addingTimeInterval(25 * 3_600)
        #expect(library.diskUsage(now: future).clearableCache > 0)
        try library.clearCache(now: future)

        #expect(try FileManager.default.contentsOfDirectory(at: paths.outbox, includingPropertiesForKeys: nil).isEmpty)
        #expect(try library.takeOut([activeExport]).isEmpty)
        let item = try #require(try database.item(id: saved.id))
        let newExport = try #require(try library.filesForDrag(item).first)
        #expect(try contents(of: newExport) == "only copy")
    }

    /// UP-07：备份也在数据目录中，算进数据库的占用，否则总占用比实际小。
    @Test func diskUsageCountsBackupsAsDatabase() throws {
        let backups = library.store.paths.backups
        let before = library.diskUsage().database
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        try Data(count: 64 * 1024).write(to: backups.appending(path: "backup.sqlite"))

        #expect(library.diskUsage().database > before)
    }

    @Test func cleanupNotifiesAfterDiskReclamationWithoutAnotherDatabaseChange() async throws {
        let library = library
        let item = try library.addFiles(
            [try makeFile("big.bin", String(repeating: "x", count: 100_000))], to: .library, as: .copy)
        _ = try library.filesForDrag(item)
        try database.deletePermanently([item.id])
        // 逻辑占用已变为零，但文件和导出缓存仍在磁盘上。
        #expect(library.diskUsage().content > 0 && library.diskUsage().cache > 0)

        let (stream, continuation) = AsyncStream<DiskUsage>.makeStream()
        let observer = NotificationCenter.default.addObserver(
            forName: Library.didCleanUp, object: database.writer, queue: nil
        ) { _ in
            continuation.yield(library.diskUsage())
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // 其他库的清理不能触发本库的刷新。
        let otherDatabase = try AppDatabase.inMemory()
        NotificationCenter.default.post(name: Library.didCleanUp, object: otherDatabase.writer)
        try library.cleanUp(now: .now.addingTimeInterval(25 * 3_600))
        continuation.finish()

        var snapshots: [DiskUsage] = []
        for await snapshot in stream { snapshots.append(snapshot) }
        #expect(snapshots.count == 1)
        #expect(snapshots.first?.content == 0)
        #expect(snapshots.first?.cache == 0)
    }

    @Test func diskUsageCountsTheContentLibrary() throws {
        let before = library.diskUsage()
        try library.addFiles([try makeFile("big.bin", String(repeating: "x", count: 100_000))], to: .library, as: .copy)

        let after = library.diskUsage()
        #expect(after.content >= before.content + 100_000)
        #expect(after.total == after.database + after.content + after.cache)
    }
}
