import Foundation
import GRDB
import Testing

@testable import Core

/// 剪贴板记录的去重和保留策略（CB-05、CB-30、CB-31）。
struct ClipboardHistoryTests {
    private let database: AppDatabase

    init() throws {
        database = try AppDatabase.inMemory()
    }

    private static func date(_ minutes: Int) -> Date {
        Date(timeIntervalSince1970: 1_793_000_000 + Double(minutes) * 60)
    }

    private static func copied(_ text: String, minutes: Int, app: String = "com.apple.Notes") -> Item {
        var item = Item(zone: .clipboard, kind: .text, title: text, sourceApp: app, createdAt: date(minutes))
        item.contentHash = text
        return item
    }

    @Test func savesRepresentationsInOrder() throws {
        let item = try database.saveClipboardItem(
            Self.copied("会议", minutes: 0),
            representations: [
                .init(itemIndex: 0, type: "public.html", data: Data("<b>会议</b>".utf8)),
                .init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("会议".utf8)),
                .init(itemIndex: 1, type: "public.utf8-plain-text", data: Data("第二项".utf8)),
            ])

        let saved = try database.representations(of: item)

        #expect(saved.map(\.type) == ["public.html", "public.utf8-plain-text", "public.utf8-plain-text"])
        #expect(saved.map(\.itemIndex) == [0, 0, 1])
        #expect(saved.map(\.position) == [0, 1, 0])
    }

    /// CB-05：同样的内容再复制一次，原条目移到最前，时间和来源 App 更新。
    @Test func sameContentMovesToTheFront() throws {
        let first = try database.saveClipboardItem(Self.copied("A", minutes: 0))
        try database.saveClipboardItem(Self.copied("B", minutes: 1))

        let again = try database.saveClipboardItem(Self.copied("A", minutes: 2, app: "com.tencent.xinWeChat"))

        #expect(again.rowID == first.rowID)
        #expect(try database.items(in: .clipboard).map(\.title) == ["A", "B"])
        let moved = try #require(try database.item(id: first.id))
        #expect(moved.createdAt == Self.date(2))
        #expect(moved.sourceApp == "com.tencent.xinWeChat")
    }

    /// CB-17：恢复旧的待保存内容不能把更新的复制记录倒退。
    @Test func replayKeepsNewerCopyTimeAndSource() throws {
        let newer = try database.saveClipboardItem(Self.copied("same", minutes: 10, app: "new.app"))
        let replayed = try database.saveClipboardItem(
            Self.copied("same", minutes: 0, app: "old.app"), preservingNewerCopies: true)

        #expect(replayed.id == newer.id)
        #expect(replayed.createdAt == Self.date(10))
        #expect(replayed.sourceApp == "new.app")
        #expect(try database.items(in: .clipboard).count == 1)
        // 真正的新捕获仍照常把同内容条目移到最前。
        let latest = try database.saveClipboardItem(
            Self.copied("same", minutes: 20, app: "latest.app"), preservingNewerCopies: true)
        #expect(latest.id == newer.id)
        #expect(latest.createdAt == Self.date(20))
        #expect(latest.sourceApp == "latest.app")
    }

    @Test func replayOfSameCapturePreservesLaterEditsAndPinning() throws {
        let capture = Self.copied("original", minutes: 0)
        var saved = try database.saveClipboardItem(capture, preservingNewerCopies: true)
        saved.title = "edited"
        saved.contentHash = "edited"
        saved.zone = .library
        try database.update(saved)

        let replayed = try database.saveClipboardItem(capture, preservingNewerCopies: true)

        #expect(replayed == saved)
        #expect(try database.items(in: .clipboard).isEmpty)
        #expect(try database.items(in: .library).count == 1)
    }

    @Test func replayOfDeletedCaptureDoesNotMakeItVisible() throws {
        let capture = Self.copied("deleted", minutes: 0)
        let saved = try database.saveClipboardItem(capture, preservingNewerCopies: true)
        try database.markDeleted([saved.id], at: Self.date(1))

        let replayed = try database.saveClipboardItem(capture, preservingNewerCopies: true)

        #expect(replayed.deletedAt == Self.date(1))
        #expect(try database.items(in: .clipboard).isEmpty)
    }

    /// CB-17：捕获去重到另一条记录后，即使用户修改或删除目标，旧临时文件也不能让它复活。
    @Test(arguments: [false, true])
    func pendingReceiptSurvivesDeduplicatedTargetChanges(deleteTarget: Bool) throws {
        var original = try database.saveClipboardItem(Self.copied("same", minutes: 0))
        let pending = Self.copied("same", minutes: 5)
        try database.savePendingClipboardItem(pending)
        #expect(try database.item(id: pending.id) == nil, "实际去重到了原条目，而不是捕获 ID")
        if deleteTarget {
            try database.clearClipboardHistory(since: nil)
        } else {
            original.title = "edited"
            original.contentHash = "edited"
            original.zone = .library
            try database.update(original)
        }

        try database.savePendingClipboardItem(pending)

        #expect(try database.items(in: .clipboard).isEmpty)
        #expect(try database.items(in: .library).count == (deleteTarget ? 0 : 1))
        #expect(try receiptIDs() == [pending.id])
    }

    @Test func pendingReceiptAndContentCommitTogether() throws {
        try database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER reject_pending_receipt BEFORE INSERT ON clipboardSaveReceipt
                    BEGIN SELECT RAISE(ABORT, 'test receipt write failure'); END
                    """)
        }
        let pending = Self.copied("transaction", minutes: 0)

        #expect(throws: (any Error).self) { try database.savePendingClipboardItem(pending) }

        #expect(try database.items(in: .clipboard).isEmpty)
        #expect(try receiptIDs().isEmpty)
    }

    @Test func pendingReceiptsAreRemovedOnlyAfterTheirSpoolIsGone() throws {
        let first = Self.copied("A", minutes: 0)
        let second = Self.copied("B", minutes: 1)
        let orphaned = Self.copied("C", minutes: 2)
        for item in [first, second, orphaned] { try database.savePendingClipboardItem(item) }
        try database.removePendingClipboardReceipt(captureID: first.id)
        #expect(try receiptIDs() == [second.id, orphaned.id])

        try database.reconcilePendingClipboardReceipts(keeping: [second.id])

        #expect(try receiptIDs() == [second.id])
        #expect(try database.items(in: .clipboard).count == 3, "回收凭据不删除内容")
    }

    private func receiptIDs() throws -> Set<UUID> {
        try database.writer.read { db in
            Set(try UUID.fetchAll(db, sql: "SELECT captureID FROM clipboardSaveReceipt"))
        }
    }

    /// CB-05、CB-15：旧版本未识别的密钥再次复制时，去重也必须更新敏感标记，不能进入分类队列。
    @Test func duplicateCopyUpdatesAutomaticSensitivity() throws {
        var legacy = Self.copied("sk-" + String(repeating: "a", count: 30), minutes: 0)
        legacy.searchText = legacy.title
        let old = try database.saveClipboardItem(legacy)
        var incoming = Self.copied(old.title, minutes: 10)
        incoming.searchText = old.searchText
        incoming.isSensitive = true

        let saved = try database.saveClipboardItem(incoming)

        #expect(saved.id == old.id)
        #expect(saved.isSensitive)
        #expect(try database.item(id: old.id)?.isSensitive == true)
        #expect(try database.itemsNeedingClassification(since: Self.date(5), limit: 10).isEmpty)
        #expect(
            try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, sensitiveOlderThan: Self.date(20)) == 1
        )
    }

    /// D-36：用户手动标记和取消标记都优先于下次复制时的自动识别。
    @Test(arguments: [false, true])
    func duplicateCopyKeepsManualSensitivity(_ manual: Bool) throws {
        var incoming = Self.copied("需要用户判断的内容", minutes: 0)
        incoming.isSensitive = !manual
        let old = try database.saveClipboardItem(incoming)
        try database.setSensitive(manual, for: [old.id])
        incoming.createdAt = Self.date(10)

        let saved = try database.saveClipboardItem(incoming)

        #expect(saved.id == old.id)
        #expect(saved.isSensitive == manual)
        #expect(try database.item(id: old.id)?.isSensitive == manual)
    }

    /// 已经钉住到库的内容再复制一次，剪贴板中有一条新的记录，库中的条目不变。
    @Test func libraryItemsAreNotMerged() throws {
        var pinned = try database.saveClipboardItem(Self.copied("地址", minutes: 0))
        pinned.zone = .library
        try database.update(pinned)

        let copiedAgain = try database.saveClipboardItem(Self.copied("地址", minutes: 5))

        #expect(copiedAgain.rowID != pinned.rowID)
        #expect(try database.item(id: pinned.id)?.createdAt == Self.date(0))
        #expect(try database.items(in: .clipboard).count == 1)
    }

    @Test func filesBecomeChildrenOfTheStack() throws {
        let stack = Item(zone: .clipboard, storage: .reference, kind: .file, title: "a, b")
        let files = ["a", "b"].map { Item(zone: .clipboard, storage: .reference, kind: .file, title: $0) }

        let saved = try database.saveClipboardItem(stack, files: files)

        #expect(try database.items(in: .clipboard).map(\.id) == [saved.id])
        for file in files {
            #expect(try database.item(id: file.id)?.parentRowID == saved.rowID)
        }
    }

    /// CB-34：删除的剪贴板条目不进入「最近删除」，过了撤销期后彻底删除。
    @Test func deletedClipboardItemsArePurgedAfterTheUndoPeriod() throws {
        let deleted = try database.saveClipboardItem(Self.copied("删掉", minutes: 0))
        let kept = try database.saveClipboardItem(Self.copied("留着", minutes: 1))
        try database.markDeleted([deleted.id], at: Self.date(10))

        #expect(try database.items(in: .clipboard).map(\.id) == [kept.id])
        #expect(try database.recentlyDeletedItems().isEmpty)

        try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, purgingDeletedBefore: Self.date(5))
        #expect(try database.item(id: deleted.id) != nil, "撤销期内不能彻底删除")

        try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, purgingDeletedBefore: Self.date(70))
        #expect(try database.item(id: deleted.id) == nil)
        #expect(try database.item(id: kept.id) != nil)
    }

    /// ST-23：旧版本只移动了堆的父条目，清理也不能提前删除库中尚可恢复的子条目。
    @Test func clipboardCleanupKeepsChildrenOfLegacyPinnedStacks() throws {
        let files = ["a", "b"].map { Item(zone: .clipboard, storage: .reference, kind: .file, title: $0) }
        var stack = try database.saveClipboardItem(
            Item(zone: .clipboard, storage: .reference, kind: .file, title: "a, b"), files: files)
        stack.zone = .library
        try database.update(stack)
        try database.markDeleted([stack.id], at: Self.date(10))

        try database.trimClipboardHistory(
            olderThan: Self.date(100), keepingAtMost: 0, purgingDeletedBefore: Self.date(70))
        try database.restore([stack.id])

        #expect(try database.files(in: stack).map(\.id) == files.map(\.id))
        #expect(try database.files(in: stack).allSatisfy { $0.deletedAt == nil })
    }

    /// CB-34：只按父条目清理后，剪贴板里真正过期的堆仍须连同子条目一起删除。
    @Test func purgingDeletedClipboardStacksAlsoRemovesChildren() throws {
        let files = ["a", "b"].map { Item(zone: .clipboard, storage: .reference, kind: .file, title: $0) }
        let stack = try database.saveClipboardItem(
            Item(zone: .clipboard, storage: .reference, kind: .file, title: "a, b"), files: files)
        try database.markDeleted([stack.id], at: Self.date(10))

        try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, purgingDeletedBefore: Self.date(70))

        #expect(try database.item(id: stack.id) == nil)
        #expect(try database.files(in: stack).isEmpty)
    }

    /// CB-13：清空最近一段时间或全部剪贴板记录，钉住到库的条目和其他时间的记录不受影响。
    @Test func clearsHistorySinceADate() throws {
        for minute in 0..<4 {
            try database.saveClipboardItem(Self.copied("\(minute)", minutes: minute))
        }
        var pinned = try database.saveClipboardItem(Self.copied("钉住", minutes: 3))
        pinned.zone = .library
        try database.update(pinned)

        #expect(try database.clearClipboardHistory(since: Self.date(2)) == 2)
        #expect(try database.items(in: .clipboard).map(\.title) == ["1", "0"])

        #expect(try database.clearClipboardHistory(since: nil) == 2)
        #expect(try database.items(in: .clipboard).isEmpty)
        #expect(try database.item(id: pinned.id) != nil)
    }

    @Test func trimsByAgeAndCount() throws {
        for minute in 0..<5 {
            try database.saveClipboardItem(Self.copied("\(minute)", minutes: minute))
        }
        var pinned = try database.saveClipboardItem(Self.copied("钉住", minutes: -100))
        pinned.zone = .library
        try database.update(pinned)

        #expect(try database.trimClipboardHistory(olderThan: Self.date(1), keepingAtMost: 10) == 1)
        #expect(try database.items(in: .clipboard).map(\.title) == ["4", "3", "2", "1"])

        #expect(try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 2) == 2)
        #expect(try database.items(in: .clipboard).map(\.title) == ["4", "3"])
        #expect(try database.item(id: pinned.id) != nil)
    }

    /// CB-15：敏感内容按单独的期限删除，钉住到库的和没有标记的不受影响；手动取消标记后不再提前删除（D-36）。
    @Test func trimsSensitiveItemsSeparately() throws {
        func sensitive(_ title: String, minutes: Int) -> Item {
            var item = Self.copied(title, minutes: minutes)
            item.isSensitive = true
            return item
        }
        let old = try database.saveClipboardItem(sensitive("旧的密钥", minutes: 0))
        let recent = try database.saveClipboardItem(sensitive("新的密钥", minutes: 10))
        let unmarked = try database.saveClipboardItem(sensitive("其实不是密钥", minutes: 0))
        let ordinary = try database.saveClipboardItem(Self.copied("普通文字", minutes: 0))
        var pinned = try database.saveClipboardItem(sensitive("钉住的密钥", minutes: 0))
        pinned.zone = .library
        try database.update(pinned)
        #expect(try database.setSensitive(false, for: [unmarked.id]) == 1)

        #expect(
            try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, sensitiveOlderThan: Self.date(5)) == 1)
        #expect(try database.item(id: old.id) == nil)
        for kept in [recent, unmarked, ordinary, pinned] {
            #expect(try database.item(id: kept.id) != nil)
        }
    }

    /// CB-32：超过总大小上限时，先从最旧的图片和文件开始删除，再删除最旧的其他条目；钉住到库的不受影响。
    @Test func trimsToTotalSizeStartingWithOldestImagesAndFiles() throws {
        func save(_ title: String, kind: ItemKind, bytes: Int, minutes: Int, zone: Zone = .clipboard) throws -> Item {
            var item = Self.copied(title, minutes: minutes)
            item.kind = kind
            let saved = try database.saveClipboardItem(
                item, representations: [.init(itemIndex: 0, type: "public.data", data: Data(count: bytes))])
            guard zone != .clipboard else { return saved }
            try database.move([saved.id], to: zone)
            return saved
        }
        let oldText = try save("旧的文字", kind: .text, bytes: 300, minutes: 0)
        let oldImage = try save("旧的图片", kind: .image, bytes: 400, minutes: 1)
        let newImage = try save("新的图片", kind: .image, bytes: 400, minutes: 2)
        let newText = try save("新的文字", kind: .text, bytes: 300, minutes: 3)
        let pinned = try save("钉住的图片", kind: .image, bytes: 5_000, minutes: -10, zone: .library)
        #expect(try database.clipboardHistorySize() == 1_400)

        // 1,400 字节，上限 1,000：删除最旧的图片就够了
        #expect(try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, totalSizeAtMost: 1_000) == 1)
        #expect(try database.item(id: oldImage.id) == nil)
        #expect(try database.clipboardHistorySize() == 1_000)

        // 上限 500：图片都删除后还超出，再删除最旧的文字
        #expect(try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 10, totalSizeAtMost: 500) == 2)
        #expect(try database.items(in: .clipboard).map(\.id) == [newText.id])
        #expect(try database.item(id: newImage.id) == nil && database.item(id: oldText.id) == nil)
        #expect(try database.item(id: pinned.id) != nil)
    }

    /// CB-32：文件引用和文件堆不占格式空间，不能为了释放容量额外删除它们。
    @Test func sizeTrimmingKeepsZeroByteReferencesAndStacks() throws {
        let reference = try database.saveClipboardItem(
            Item(zone: .clipboard, storage: .reference, kind: .file, title: "保留的文件", createdAt: Self.date(0)))
        let files = ["a", "b"].map { Item(zone: .clipboard, storage: .reference, kind: .file, title: $0) }
        let stack = try database.saveClipboardItem(
            Item(zone: .clipboard, storage: .reference, kind: .file, title: "保留的堆", createdAt: Self.date(1)),
            files: files)
        let text = try database.saveClipboardItem(
            Self.copied("超出上限的文字", minutes: 2),
            representations: [.init(itemIndex: 0, type: "public.utf8-plain-text", data: Data(repeating: 65, count: 12))]
        )

        #expect(try database.clipboardHistorySize() == 12)
        #expect(try database.trimClipboardHistory(olderThan: nil, keepingAtMost: 100, totalSizeAtMost: 8) == 1)
        #expect(try database.item(id: text.id) == nil)
        #expect(try database.item(id: reference.id) != nil)
        #expect(try database.item(id: stack.id) != nil)
        #expect(try database.files(in: stack).map(\.id) == files.map(\.id))
        #expect(try database.clipboardHistorySize() == 0)
    }
}
