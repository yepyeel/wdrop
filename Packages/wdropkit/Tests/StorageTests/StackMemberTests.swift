import Core
import Foundation
import GRDB
import Testing

@testable import Storage

/// ST-05、ST-13、D-12：真实文件验证单个成员离开堆后，剩余成员、撤销和最近删除仍能保全内容。
final class StackMemberTests {
    private let root = URL.temporaryDirectory.appending(path: "wdrop-stack-members-\(UUID())")
    private let library: Library
    private var database: AppDatabase { library.database }

    init() throws {
        library = Library(
            database: try AppDatabase.inMemory(),
            store: ContentStore(paths: AppPaths(root: root.appending(path: "store"))))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func stack(as storage: StorageMode = .copy, zone: Zone = .library, at date: Date = .now) throws -> Item {
        let urls = try ["first.txt", "second.txt"].map { name in
            let url = root.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }
        return try library.addFiles(urls, to: zone, as: storage, at: date)
    }

    private func content(_ file: Item) throws -> String {
        let url = try #require(library.currentURL(of: file))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test(arguments: [StorageMode.reference, .copy, .moved])
    func removingMemberKeepsFilesAndUndoRestoresStack(_ storage: StorageMode) throws {
        let stack = try stack(as: storage)
        let files = try library.files(in: stack)
        let deletion = try database.deleteReversibly([files[0].id])

        #expect(try library.files(in: stack).map(\.id) == [files[1].id])
        #expect(try database.recentlyDeletedItems().map(\.id) == [files[0].id])
        #expect(try database.item(id: files[0].id)?.parentRowID == nil)
        #expect(try content(files[0]) == "first.txt")
        #expect(try content(files[1]) == "second.txt")
        let current = try #require(try database.item(id: stack.id))
        #expect(current.title == "second.txt")
        #expect(current.byteSize == files[1].byteSize)
        #expect(!current.searchText.contains("first.txt"))
        #expect(try library.filesForDrag(stack).map(\.lastPathComponent) == ["second.txt"])

        try database.undoDeletion(deletion)
        #expect(try library.files(in: stack).map(\.id) == files.map(\.id))
        #expect(try database.recentlyDeletedItems().isEmpty)
        #expect(try database.item(id: stack.id)?.title == stack.title)
    }

    @Test func lastMemberUndoRecreatesStackAndCollectionWithoutOverwritingRows() throws {
        let stack = try stack()
        let files = try library.files(in: stack)
        let collection = try database.createCollection(named: "Work")
        try database.addItems([stack.id], to: collection.id)
        try database.rename(stack.id, to: "Keep this name")
        let deletion = try database.deleteReversibly(files.map(\.id))
        #expect(try database.item(id: stack.id) == nil)
        #expect(Set(try database.recentlyDeletedItems().map(\.id)) == Set(files.map(\.id)))
        let unrelated = try database.insert(Item(zone: .library, kind: .text, title: "unrelated"))

        try database.undoDeletion(deletion)
        let restored = try #require(try database.item(id: stack.id))
        #expect(restored.title == "Keep this name" && restored.isRenamed)
        #expect(try library.files(in: restored).map(\.id) == files.map(\.id))
        #expect(try database.collectionIDs(containingAll: [stack.id]) == [collection.id])
        #expect(try database.item(id: unrelated.id)?.title == "unrelated")
    }

    @Test func removedMemberSurvivesPermanentDeletionOfOriginalStack() throws {
        let stack = try stack(as: .moved)
        let files = try library.files(in: stack)
        try database.markDeleted([files[0].id])
        try database.deletePermanently([stack.id])
        try library.cleanUp()
        #expect(try content(files[0]) == "first.txt")
        #expect(try database.recentlyDeletedItems().map(\.id) == [files[0].id])
        try database.restore([files[0].id])
        let restored = try #require(try database.item(id: files[0].id))
        #expect(restored.parentRowID == nil && restored.deletedAt == nil)
        #expect(try library.filesForDrag(restored).count == 1)
    }

    @Test func puttingBackAndTakingOutOnlyAffectSelectedMembers() throws {
        let stack = try stack(as: .moved)
        let files = try library.files(in: stack)
        let restored = try library.putBack(files[0])
        #expect(try String(contentsOf: restored[0], encoding: .utf8) == "first.txt")
        #expect(try library.files(in: stack).map(\.id) == [files[1].id])
        let exported = try library.prepareFileDrag(files[1])
        let destination = root.appending(path: "received.txt")
        try FileManager.default.moveItem(at: exported.urls[0], to: destination)
        #expect(try library.takeOut([exported]) == [files[1].id])
        #expect(try database.item(id: stack.id) == nil)
        try library.cleanUp()
        #expect(try String(contentsOf: destination, encoding: .utf8) == "second.txt")
        #expect(try String(contentsOf: restored[0], encoding: .utf8) == "first.txt")
    }

    @Test func pinningMemberCannotBePurgedWithOriginalShelfStack() throws {
        let stack = try stack(as: .reference, zone: .shelf)
        let files = try library.files(in: stack)
        try library.pin(files[0], convertsReferences: true)
        let pinned = try #require(try database.item(id: files[0].id))
        #expect(pinned.parentRowID == nil && pinned.zone == .library && pinned.storage == .copy)
        #expect(try library.files(in: stack).map(\.id) == [files[1].id])
        try database.purgeShelf(idleBefore: .distantFuture, deletedBefore: .distantFuture)
        try library.cleanUp()
        #expect(try content(pinned) == "first.txt")
        #expect(try database.items(in: .library).map(\.id) == [pinned.id])
        #expect(try String(contentsOf: root.appending(path: "second.txt"), encoding: .utf8) == "second.txt")
    }

    @Test func usingMemberKeepsShelfStackFromExpiring() throws {
        let stack = try stack(as: .reference, zone: .shelf)
        let file = try library.files(in: stack)[0]
        let future = Date.now.addingTimeInterval(3600)
        try database.markUsed(file.id, at: future, movesToFront: false)
        try database.purgeShelf(idleBefore: future.addingTimeInterval(-60), deletedBefore: .distantPast)
        #expect(try database.item(id: stack.id) != nil)
        #expect(try library.files(in: stack).count == 2)
    }

    /// ST-11、ST-13：整堆最近使用过，脱离成员不能退回旧的闲置时间而被下一次清理立即删除。
    @Test(arguments: [false, true])
    func detachedShelfMemberKeepsRecentStackUse(undoPin: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let stack = try stack(as: .reference, zone: .shelf, at: now.addingTimeInterval(-10 * 86_400))
        let file = try library.files(in: stack)[0]
        try database.markUsed(stack.id, at: now, movesToFront: false)
        if undoPin {
            let memberships = try database.stackMemberships(of: [file.id])
            try library.pin(file, convertsReferences: true)
            try database.undoPinning([file], memberships: memberships)
        } else {
            try library.convertToCopy(file)
        }
        let detached = try #require(try database.item(id: file.id))
        #expect(detached.parentRowID == nil && detached.storage == .copy)
        #expect(detached.lastUsedAt == now)
        try library.cleanUp(now: now)
        #expect(try database.item(id: stack.id) != nil)
        #expect(try database.item(id: file.id) != nil)
        #expect(try content(detached) == "first.txt")

        // 真正闲置超过默认三天后仍正常清理，不会因为修复而永久保留。
        try library.cleanUp(now: now.addingTimeInterval(4 * 86_400))
        #expect(try database.item(id: file.id) == nil)
        #expect(try String(contentsOf: root.appending(path: "first.txt"), encoding: .utf8) == "first.txt")
    }

    @Test func detachingMemberDoesNotRollBackItsNewerTimes() throws {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let stack = try stack(as: .reference, zone: .shelf, at: now.addingTimeInterval(-10 * 86_400))
        let file = try library.files(in: stack)[0]
        try database.writer.write { db in
            try db.execute(
                sql: "UPDATE item SET createdAt = ?, lastUsedAt = ? WHERE id = ?",
                arguments: [now, now, file.id])
        }
        try library.convertToCopy(file)
        let detached = try #require(try database.item(id: file.id))
        #expect(detached.createdAt == now && detached.lastUsedAt == now)
        try library.cleanUp(now: now)
        #expect(try database.item(id: file.id) != nil)
        #expect(try content(detached) == "first.txt")
    }

    /// D-90：撤销钉住成员后，钉住的时间不能跟着成员回到堆上，把整堆带到最前。
    @Test func undoingAPinnedMemberLeavesTheStackWhereItWas() throws {
        let stack = try stack(zone: .shelf, at: Date(timeIntervalSince1970: 1_793_000_000))
        let file = try library.files(in: stack)[0]
        let memberships = try database.stackMemberships(of: [file.id])
        try library.pin(file, convertsReferences: false)
        #expect(try database.item(id: file.id)?.createdAt ?? .distantPast > stack.createdAt)

        try database.undoPinning([file], memberships: memberships)

        let restored = try #require(try database.item(id: stack.id))
        #expect(restored.createdAt == stack.createdAt)
        #expect(try library.files(in: stack).count == 2)
    }

    /// ST-11、CB-24：独立期间使用了成员，撤销钉住重新组成堆也不能失去这次使用记录。
    @Test(arguments: [false, true])
    func rejoiningMemberKeepsLatestRetentionTime(parentUsedLater: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let stack = try stack(zone: .shelf, at: now.addingTimeInterval(-10 * 86_400))
        let file = try library.files(in: stack)[0]
        let memberships = try database.stackMemberships(of: [file.id])
        try library.pin(file, convertsReferences: false)
        try database.markUsed(file.id, at: now, movesToFront: true)
        let latest = parentUsedLater ? now.addingTimeInterval(86_400) : now
        if parentUsedLater { try database.markUsed(stack.id, at: latest, movesToFront: true) }
        try database.undoPinning([file], memberships: memberships)

        let restored = try #require(try database.item(id: stack.id))
        #expect(restored.createdAt == latest && restored.lastUsedAt == latest)
        try library.cleanUp(now: latest)
        #expect(try library.files(in: stack).count == 2)
        #expect(try content(file) == "first.txt")
    }

    @Test func recreatingEmptyStackKeepsDetachedMembersRecentUse() throws {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let stack = try stack(zone: .shelf, at: now.addingTimeInterval(-10 * 86_400))
        let files = try library.files(in: stack)
        let ids = files.map(\.id)
        let memberships = try database.stackMemberships(of: ids)
        for file in files { try library.pin(file, convertsReferences: false) }
        #expect(try database.item(id: stack.id) == nil)
        try database.markUsed(files[0].id, at: now, movesToFront: true)
        try database.undoPinning(files, memberships: memberships)

        try library.cleanUp(now: now)
        #expect(try library.files(in: stack).count == 2)
        #expect(try database.item(id: stack.id)?.lastUsedAt == now)
        #expect(try content(files[0]) == "first.txt")
        #expect(try content(files[1]) == "second.txt")
    }

    /// CB-33、ST-13：批量撤销各自回到原区域；恢复分组失败时，区域变化也必须一起回滚。
    @Test(arguments: [false, true])
    func undoPinningRestoresAllZonesAtomically(failsRestoration: Bool) throws {
        let shelf = try stack(zone: .shelf)
        let history = try stack(as: .reference, zone: .clipboard)
        let files = try [library.files(in: shelf)[0], library.files(in: history)[0]]
        let memberships = try database.stackMemberships(of: files.map(\.id))
        for file in files { try library.pin(file, convertsReferences: false) }
        if failsRestoration {
            try database.writer.write { db in
                try db.execute(
                    sql: """
                        CREATE TRIGGER reject_unpin BEFORE UPDATE OF parentRowID ON item
                        WHEN OLD.parentRowID IS NULL AND NEW.parentRowID IS NOT NULL
                        BEGIN SELECT RAISE(ABORT, 'test restoration failure'); END
                        """)
            }
            #expect(throws: (any Error).self) { try database.undoPinning(files, memberships: memberships) }
            for file in files {
                let current = try #require(try database.item(id: file.id))
                #expect(current.zone == .library && current.parentRowID == nil)
                #expect(try content(current) == "first.txt")
            }
        } else {
            try database.undoPinning(files, memberships: memberships)
            for file in files {
                let current = try #require(try database.item(id: file.id))
                #expect(current.zone == file.zone && current.parentRowID == file.parentRowID)
                #expect(try content(current) == "first.txt")
            }
        }
    }

    /// ST-13、D-12：父堆期间也转成副本后，应按当前兼容状态挂回，不能让唯一副本独立过期。
    @Test func undoPinningUsesCurrentParentStorage() throws {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let stack = try stack(as: .reference, zone: .shelf, at: now.addingTimeInterval(-4 * 86_400))
        let file = try library.files(in: stack)[0]
        let memberships = try database.stackMemberships(of: [file.id])
        try library.pin(file, convertsReferences: true)
        let pinned = try #require(try database.item(id: file.id))
        try FileManager.default.removeItem(at: root.appending(path: "first.txt"))
        try library.convertToCopy(stack)
        try database.rename(stack.id, to: "Current group name")
        try database.markUsed(stack.id, at: now, movesToFront: false)

        try database.undoPinning([file], memberships: memberships)
        let parent = try #require(try database.item(id: stack.id))
        #expect(parent.storage == .copy && parent.title == "Current group name")
        #expect(try database.item(id: file.id)?.parentRowID == parent.rowID)
        #expect(try library.files(in: stack).count == 2)
        try library.cleanUp(now: now)
        #expect(try database.item(id: file.id) != nil)
        #expect(try content(pinned) == "first.txt")
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "first.txt").path))
    }

    @Test func failedDeletionRollsBackMemberAndStack() throws {
        let stack = try stack()
        let files = try library.files(in: stack)
        try database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER reject_deletion BEFORE UPDATE OF deletedAt ON item
                    BEGIN SELECT RAISE(ABORT, 'test deletion failure'); END
                    """)
        }
        #expect(throws: (any Error).self) { try database.deleteReversibly([files[0].id]) }
        #expect(try library.files(in: stack).map(\.id) == files.map(\.id))
        #expect(try database.item(id: stack.id)?.title == stack.title)
        #expect(try database.recentlyDeletedItems().isEmpty)
    }

    @Test func staleStackCannotExportMembersOfReusedRowID() throws {
        let original = try stack()
        try database.deletePermanently([original.id])
        let replacement = try stack()
        // SQLite 可以重用已删除的整数主键；外部卡片快照仍携带旧 rowID。
        #expect(original.rowID == replacement.rowID)
        #expect(try database.files(in: original).isEmpty)
        #expect(throws: StorageError.notFound) { try library.filesForDrag(original) }
        #expect(try library.files(in: replacement).count == 2)
    }

    /// ST-23、D-38：普通恢复没有即时撤销的快照，集合关系必须随独立成员保存在数据库中。
    @Test(arguments: [StorageMode.reference, .copy, .moved], [false, true])
    func restoredMembersKeepEveryCollection(_ storage: StorageMode, removeAll: Bool) throws {
        let stack = try stack(as: storage)
        let files = try library.files(in: stack)
        let collections = try ["Work", "Archive"].map { try database.createCollection(named: $0) }
        for collection in collections { try database.addItems([stack.id], to: collection.id) }
        let ids = removeAll ? files.map(\.id) : [files[0].id]
        _ = try database.deleteReversibly(ids)
        #expect(try database.collectionIDs(containingAll: ids) == Set(collections.map(\.id)))
        #expect(Set(try database.recentlyDeletedItems().map(\.id)) == Set(ids))

        try database.restore(ids)
        #expect(try database.collectionIDs(containingAll: ids) == Set(collections.map(\.id)))
        for id in ids {
            let restored = try #require(try database.item(id: id))
            #expect(restored.parentRowID == nil && restored.deletedAt == nil && restored.zone == .library)
            #expect(try content(restored) == restored.title)
        }
    }

    @Test func convertingMemberKeepsCollectionsAndDoesNotRecreateDeletedCollection() throws {
        let stack = try stack(as: .reference)
        let files = try library.files(in: stack)
        let kept = try database.createCollection(named: "Keep")
        let removed = try database.createCollection(named: "Remove")
        for collection in [kept, removed] { try database.addItems([stack.id], to: collection.id) }
        try database.deleteCollection(removed.id)
        try library.convertToCopy(files[0])
        let converted = try #require(try database.item(id: files[0].id))
        #expect(converted.storage == .copy && converted.parentRowID == nil)
        #expect(try database.collectionIDs(containingAll: [converted.id]) == [kept.id])
        #expect(try database.collectionIDs(containingAll: [stack.id]) == [kept.id])
        #expect(try content(converted) == "first.txt")
    }

    @Test func undoThenRemovingStackFromCollectionDoesNotLeaveHiddenMemberships() throws {
        let stack = try stack()
        let file = try library.files(in: stack)[0]
        let collection = try database.createCollection(named: "Work")
        try database.addItems([stack.id], to: collection.id)
        let deletion = try database.deleteReversibly([file.id])
        try database.undoDeletion(deletion)
        try database.removeItems([stack.id], from: collection.id)
        _ = try database.deleteReversibly([file.id])
        try database.restore([file.id])
        #expect(try database.collectionIDs(containingAll: [file.id]).isEmpty)
    }

    /// ST-13、SE-02：本地缺失成员重新定位后，父堆必须使用新名称和路径，不涉及外置盘状态刷新。
    @Test(arguments: [false, true])
    func relocatingMemberRefreshesStackMetadata(isStackRenamed: Bool) throws {
        let stack = try stack(as: .reference)
        let file = try library.files(in: stack)[0]
        if isStackRenamed { try database.rename(stack.id, to: "Custom group") }
        try FileManager.default.removeItem(at: root.appending(path: "first.txt"))
        #expect(try library.checkHealth(of: file) == .missing)
        let replacement = root.appending(path: "RELOCATED-QUANTUM-RECEIPT.txt")
        try Data("replacement content".utf8).write(to: replacement)
        try library.relocate(file, to: replacement)
        let refreshed = try #require(try database.item(id: stack.id))
        #expect(refreshed.title == (isStackRenamed ? "Custom group" : "RELOCATED-QUANTUM-RECEIPT.txt, second.txt"))
        #expect(refreshed.searchText.contains(replacement.lastPathComponent))
        #expect(!refreshed.searchText.contains("first.txt"))
        let relocated = try #require(try database.item(id: file.id))
        #expect(try content(relocated) == "replacement content")
        #expect(relocated.parentRowID == stack.rowID)
    }
}
