import Core
import Foundation
import GRDB
import Testing

@testable import Classification

/// JV-09、JV-10、JV-21、JV-22：内存/临时数据库与模拟服务，不访问真实条目或桌面。
struct ClassificationManagementTests {
    private let database = try! AppDatabase.inMemory()
    private let since = Date.now.addingTimeInterval(-60)
    private let all = Set(Zone.allCases)

    private func insert(
        _ title: String = "a sufficiently long note", zone: Zone = .clipboard,
        old: Bool = false
    ) throws -> Item {
        try database.insert(
            Item(
                zone: zone, kind: .text, title: title, searchText: title,
                createdAt: old ? since.addingTimeInterval(-3600) : .now))
    }

    private func classifier(_ key: String, zones: Set<Zone>? = nil, zoneSince: [Zone: Date] = [:]) -> Classifier {
        Classifier(
            database: database,
            client: DecisionClient(
                configuration: .init(provider: .typeSafe, apiKey: key), session: StubProtocol.session),
            since: since, zones: zones ?? all, zoneSince: zoneSince, retryDelay: { _ in .zero })
    }

    private func item(_ id: Item.ID) throws -> Item { try #require(try database.item(id: id)) }

    @Test func scopeDefaultsAndIndependentPersistence() throws {
        let name = "classification-scope-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        // D-81：剪贴板默认不分类，注册默认值前后读出来一样
        #expect(ClassificationPreferences(defaults: defaults).zones == [.shelf, .library])
        Preferences.registerDefaults(in: defaults)
        #expect(ClassificationPreferences(defaults: defaults).zones == [.shelf, .library])
        defaults.set(true, forKey: Preferences.Key.classificationClipboard)
        #expect(ClassificationPreferences(defaults: defaults).zones == all)
        defaults.set(false, forKey: Preferences.Key.classificationShelf)
        #expect(ClassificationPreferences(defaults: defaults).zones == [.clipboard, .library])
        defaults.set(false, forKey: Preferences.Key.classificationClipboard)
        defaults.set(false, forKey: Preferences.Key.classificationLibrary)
        #expect(ClassificationPreferences(defaults: defaults).zones.isEmpty)
        defaults.set(true, forKey: Preferences.Key.classificationShelf)
        #expect(ClassificationPreferences(defaults: defaults).zones == [.shelf])
        #expect(ClassificationPreferences(defaults: defaults).zoneSince.isEmpty)
        let reenabled = Date(timeIntervalSince1970: 1_800_000_000)
        defaults.set(reenabled.timeIntervalSince1970, forKey: ClassificationPreferences.sinceKey(.shelf))
        #expect(ClassificationPreferences(defaults: defaults).zoneSince == [.shelf: reenabled])
    }

    /// D-81：剪贴板不在范围内时不发送；钉住到库后按库的范围自动分类。开启之前放进来的条目仍只经补分类发送（D-46）。
    @Test func pinningClassifiesItemsCopiedWhileClipboardIsOutOfScope() async throws {
        let scope: Set<Zone> = [.shelf, .library]
        let copied = try insert("copied while the clipboard is out of scope")
        let old = try insert("copied before classification was enabled", old: true)
        let key = StubProtocol.register { _, _ in StubAnswer.jev("source_code") }

        #expect(await classifier(key, zones: scope).drain())
        #expect(StubProtocol.requests(for: key).isEmpty)
        #expect(try item(copied.id).classifiedAt == nil)

        try database.move([copied.id, old.id], to: .library)
        #expect(await classifier(key, zones: scope).drain())
        #expect(StubProtocol.requests(for: key).count == 1)
        #expect(try item(copied.id).category == "source_code")
        #expect(try item(old.id).classifiedAt == nil)
    }

    /// 区域关闭期间放进来的条目晚于总开关的开启时间，重新开启后也不能不经确认自动发送。
    @Test func reenabledScopeOnlySendsItemsAddedAfterward() async throws {
        let duringOff = try insert("copied while the scope was off", zone: .clipboard)
        let reenabled = Date.now.addingTimeInterval(1)
        let library = try insert("library note without a scope change", zone: .library)
        let later = try database.insert(
            Item(
                zone: .clipboard, kind: .text, title: "copied after reenabling", searchText: "copied after reenabling",
                createdAt: reenabled.addingTimeInterval(1)))
        let zoneSince: [Zone: Date] = [.clipboard: reenabled]
        #expect(
            Set(try database.itemsNeedingClassification(since: since, zoneSince: zoneSince, limit: 10).map(\.id))
                == [later.id, library.id])
        #expect(try database.classificationCandidates(zones: all, ignoredApps: []).map(\.id).contains(duringOff.id))
        let key = StubProtocol.register { _, _ in StubAnswer.jev("other") }
        #expect(await classifier(key, zoneSince: zoneSince).drain())
        #expect(StubProtocol.requests(for: key).count == 2)
        #expect(try item(duringOff.id).classifiedAt == nil)
        #expect(try database.enqueueClassification(zones: all, ignoredApps: [], ids: [duringOff.id]) == 1)
        #expect(await classifier(key, zoneSince: zoneSince).drain())
        #expect(try item(duringOff.id).category == "other")
    }

    /// D-46：粘贴后移到最前（CB-24）只改排序时间，开启前和区域关闭期间放进来的条目不会因此自动发送；再次复制才算新放进来。
    @Test func movingToFrontDoesNotMakeItemsNew() throws {
        var original = Item(
            zone: .clipboard, kind: .text, title: "copied before enabling", searchText: "copied before enabling",
            createdAt: since.addingTimeInterval(-3600))
        original.contentHash = "same-text"
        original = try database.saveClipboardItem(original)
        let duringOff = try insert("copied while the scope was off")
        let reenabled = Date.now.addingTimeInterval(1)
        let zoneSince: [Zone: Date] = [.clipboard: reenabled]
        try database.markUsed(original.id, movesToFront: true)
        try database.markUsed(duringOff.id, at: reenabled.addingTimeInterval(1), movesToFront: true)
        #expect(try item(original.id).createdAt > since)
        #expect(try item(duringOff.id).addedAt != nil)
        #expect(try database.itemsNeedingClassification(since: since, zoneSince: zoneSince, limit: 10).isEmpty)
        #expect(
            Set(try database.classificationCandidates(zones: all, ignoredApps: []).map(\.id))
                == [original.id, duringOff.id])
        var again = Item(
            zone: .clipboard, kind: .text, title: "copied before enabling", searchText: "copied before enabling",
            createdAt: reenabled.addingTimeInterval(2))
        again.contentHash = "same-text"
        #expect(try database.saveClipboardItem(again).id == original.id)
        #expect(try item(original.id).addedAt == nil)
        #expect(
            try database.itemsNeedingClassification(since: since, zoneSince: zoneSince, limit: 10).map(\.id)
                == [original.id])
    }

    /// D-46：确认之后、写入之前关闭了开关或分类范围，后台入队写入时发现代数变了就放弃。
    @Test func enqueueAfterInvalidationIsDropped() throws {
        let name = "classification-epoch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let original = try insert(old: true)
        let epoch = ClassificationPreferences.requestEpoch(in: defaults)
        ClassificationPreferences.invalidateQueuedRequests(in: defaults)
        #expect(ClassificationPreferences.requestEpoch(in: defaults) == epoch + 1)
        #expect(
            try database.enqueueClassification(
                zones: all, ignoredApps: [], ids: [original.id],
                isCurrent: { Self.epoch(suiteName: name) == epoch }) == 0)
        #expect(try item(original.id).classificationRequest == nil)
        let current = ClassificationPreferences.requestEpoch(in: defaults)
        #expect(
            try database.enqueueClassification(
                zones: all, ignoredApps: [], ids: [original.id],
                isCurrent: { Self.epoch(suiteName: name) == current }) == 1)
    }

    /// UserDefaults 不是 Sendable，写入事务中的核对按名称重新打开同一个设置域。
    private static func epoch(suiteName: String) -> Int {
        UserDefaults(suiteName: suiteName).map { ClassificationPreferences.requestEpoch(in: $0) } ?? -1
    }

    /// 关闭总开关或某个区域时撤回排队的补分类和重新分类，已有分类保留，之后仍可补分类。
    @Test func turningOffWithdrawsQueuedRequests() async throws {
        let clipboard = try insert(zone: .clipboard, old: true)
        let shelf = try insert(zone: .shelf, old: true)
        let classified = try insert("already categorized", zone: .library, old: true)
        try database.saveClassification(
            category: "other", confidence: 0.9, model: "old", suggestion: nil, for: classified.id)
        #expect(try database.enqueueClassification(zones: all, ignoredApps: []) == 2)
        #expect(
            try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true, ids: [classified.id]) == 1
        )
        #expect(try database.cancelClassificationRequests(in: [.clipboard]) == 1)
        #expect(try item(clipboard.id).classificationRequest == nil)
        #expect(try item(shelf.id).classificationRequest != nil)
        #expect(try database.cancelClassificationRequests() == 2)
        let key = StubProtocol.register { _, _ in StubAnswer.jev("log_error") }
        #expect(await classifier(key).drain())
        #expect(StubProtocol.requests(for: key).isEmpty)
        #expect(try item(classified.id).category == "other")
        #expect(try item(classified.id).classificationForcesRequest == false)
        #expect(
            Set(try database.classificationCandidates(zones: all, ignoredApps: []).map(\.id)) == [
                clipboard.id, shelf.id,
            ])
    }

    @Test func scopeControlsAutomaticAndExplicitQueues() async throws {
        let clipboard = try insert(zone: .clipboard)
        let shelf = try insert(zone: .shelf)
        let library = try insert(zone: .library)
        let key = StubProtocol.register { _, _ in StubAnswer.jev("other") }
        #expect(try database.enqueueClassification(zones: [.shelf], ignoredApps: []) == 1)
        #expect(await classifier(key, zones: []).drain())
        #expect(StubProtocol.requests(for: key).isEmpty)
        #expect(await classifier(key, zones: [.clipboard]).drain())
        #expect(try item(clipboard.id).category == "other")
        #expect(try item(shelf.id).classificationRequest != nil)
        #expect(try item(library.id).classifiedAt == nil)
        #expect(await classifier(key, zones: [.shelf]).drain())
        #expect(try item(shelf.id).classificationRequest == nil)
        #expect(StubProtocol.requests(for: key).count == 2)
    }

    @Test func backfillRequiresExplicitConsentAndDoesNotResetExistingResults() async throws {
        let old = try insert(old: true)
        let manual = try insert("manual category text", old: true)
        let automatic = try insert("automatic category text", old: true)
        try database.setCategory("report_doc", for: [manual.id])
        try database.saveClassification(
            category: "other", confidence: 0.9, model: "old", suggestion: nil, for: automatic.id)
        let key = StubProtocol.register { _, _ in StubAnswer.jev("log_error") }
        #expect(await classifier(key).drain())
        #expect(StubProtocol.requests(for: key).isEmpty)
        let preview = try database.classificationCandidates(zones: all, ignoredApps: [])
        #expect(preview.map(\.id) == [old.id])
        #expect(try item(old.id).classificationRequest == nil)
        #expect(try database.enqueueClassification(zones: all, ignoredApps: [], ids: preview.map(\.id)) == 1)
        #expect(try database.enqueueClassification(zones: all, ignoredApps: []) == 0)
        #expect(await classifier(key).drain())
        #expect(try item(old.id).category == "log_error")
        #expect(try item(manual.id).categorySource == .manual)
        #expect(try item(automatic.id).category == "other")
    }

    @Test func privacyAndEligibilityAreSharedByPreviewAndQueue() throws {
        let allowed = try insert(old: true)
        let ignored = try insert("ignored app text", old: true)
        let sensitive = try insert("sensitive text", old: true)
        let image = try insert("image text", old: true)
        let short = try insert("tiny", old: true)
        let deleted = try insert("deleted text", old: true)
        try database.writer.write { db in
            try Item.filter(Item.Columns.id == ignored.id).updateAll(db, Item.Columns.sourceApp.set(to: "ignored"))
            try Item.filter(Item.Columns.id == sensitive.id).updateAll(db, Item.Columns.isSensitive.set(to: true))
            try Item.filter(Item.Columns.id == image.id).updateAll(db, Item.Columns.kind.set(to: "image"))
            try Item.filter(Item.Columns.id == deleted.id).updateAll(db, Item.Columns.deletedAt.set(to: Date.now))
        }
        #expect(try database.classificationCandidates(zones: all, ignoredApps: ["ignored"]).map(\.id) == [allowed.id])
        let plan = try ClassificationPlan(
            database: database, zones: all, ignoredApps: ["ignored"], excerptLength: 4_000)
        #expect(plan.ids == [allowed.id])
        #expect(try ClassificationPlan(database: database, zones: [], ignoredApps: [], excerptLength: 4_000).count == 0)
        #expect(
            try database.enqueueClassification(
                zones: all, ignoredApps: ["ignored"], reclassify: true,
                ids: [allowed.id, ignored.id, sensitive.id, image.id, short.id, deleted.id], includeManual: true) == 1)
        // 预览后变敏感，确认时仍不会入队。
        try database.setSensitive(true, for: [allowed.id])
        #expect(try database.enqueueClassification(zones: all, ignoredApps: [], ids: [allowed.id]) == 0)
    }

    @Test func reclassificationForcesRequestInsteadOfUsingDuplicateCache() async throws {
        var first = try insert("original classification", old: true)
        first.contentHash = "same-content"
        var second = try insert("duplicate classification", old: true)
        second.contentHash = "same-content"
        let storedFirst = first
        let storedSecond = second
        try await database.writer.write { db in
            try storedFirst.update(db)
            try storedSecond.update(db)
        }
        for id in [first.id, second.id] {
            try database.saveClassification(category: "other", confidence: 0.9, model: "old", suggestion: nil, for: id)
        }
        try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true, ids: [second.id])
        #expect(try item(second.id).category == "other")
        let key = StubProtocol.register { _, _ in StubAnswer.jev("report_doc") }
        #expect(await classifier(key).drain())
        #expect(StubProtocol.requests(for: key).count == 1)
        #expect(try item(second.id).category == "report_doc")
        #expect(try item(first.id).category == "other")
    }

    @Test func manualCategoriesNeedConsentAndWinAgainstLateResponses() async throws {
        let original = try insert(old: true)
        try database.setCategory("contract_legal", for: [original.id])
        #expect(try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true) == 0)
        #expect(
            try database.enqueueClassification(
                zones: all, ignoredApps: [], reclassify: true,
                ids: [original.id], includeManual: true) == 1)
        let db = database
        let key = StubProtocol.register { _, _ in
            try db.setCategory("invoice_receipt", for: [original.id])
            return StubAnswer.jev("other")
        }
        #expect(await classifier(key).drain())
        #expect(try item(original.id).category == "invoice_receipt")
        #expect(try item(original.id).categorySource == .manual)
        #expect(try item(original.id).classificationRequest == nil)
    }

    @Test func requestVersionsRejectOldSuccessAndFailure() throws {
        let original = try insert(old: true)
        try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true)
        let first = try #require(item(original.id).classificationRequest)
        try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true)
        let second = try #require(item(original.id).classificationRequest)
        #expect(first != second)
        try database.saveClassification(
            category: "other", confidence: 1, model: "old", suggestion: nil,
            for: original.id, request: first)
        try database.saveClassification(
            category: nil, confidence: nil, model: nil, suggestion: nil,
            for: original.id, request: first)
        #expect(try item(original.id).classificationRequest == second)
        #expect(try item(original.id).category == nil)
        try database.saveClassification(
            category: "report_doc", confidence: 1, model: "new", suggestion: nil,
            for: original.id, request: second)
        #expect(try item(original.id).category == "report_doc")
    }

    @Test func failedReclassificationRetainsOldCategory() async throws {
        let original = try insert(old: true)
        try database.setCategory("report_doc", for: [original.id])
        try database.enqueueClassification(
            zones: all, ignoredApps: [], reclassify: true,
            ids: [original.id], includeManual: true)
        let key = StubProtocol.register { _, _ in .init(status: 400, json: "{}") }
        #expect(await classifier(key).drain())
        #expect(try item(original.id).category == "report_doc")
        #expect(try item(original.id).categorySource == .manual)
        #expect(try item(original.id).classificationRequest == nil)
    }

    /// D-47：低置信度结果不写入分类，重新分类时保留原分类，包括确认替换的手动分类；没有原分类的条目照常记下建议。
    @Test func lowConfidenceReclassificationKeepsOriginalCategory() async throws {
        let automatic = try insert("automatic category text", old: true)
        let manual = try insert("manual category text", old: true)
        let manualNone = try insert("manual without category", old: true)
        let uncategorized = try insert("never categorized text", old: true)
        try database.saveClassification(
            category: "other", confidence: 0.9, model: "old", suggestion: nil, for: automatic.id)
        try database.setCategory("contract_legal", for: [manual.id])
        try database.setCategory(nil, for: [manualNone.id])
        #expect(
            try database.enqueueClassification(
                zones: all, ignoredApps: [], reclassify: true,
                ids: [automatic.id, manual.id, manualNone.id, uncategorized.id], includeManual: true) == 4)
        let key = StubProtocol.register { _, _ in StubAnswer.jev("report_doc", confidence: 0.3) }
        #expect(await classifier(key).drain())
        #expect(StubProtocol.requests(for: key).count == 4)
        let kept = try item(automatic.id)
        #expect(kept.category == "other" && kept.categorySource == .jev && kept.categoryModel == "old")
        #expect(try item(manual.id).category == "contract_legal")
        #expect(try item(manual.id).categorySource == .manual)
        #expect(try item(manualNone.id).categorySource == .manual)
        let fresh = try item(uncategorized.id)
        #expect(fresh.category == nil && fresh.categorySuggestion == "report_doc" && fresh.classifiedAt != nil)
        #expect(try database.itemsNeedingClassification(since: since, limit: 10).isEmpty)
    }

    @Test func retriesRecheckPrivacyAndArea() async throws {
        let original = try insert()
        let db = database
        let key = StubProtocol.register { _, _ in
            _ = try db.writer.write { db in
                try Item.filter(Item.Columns.id == original.id).updateAll(db, Item.Columns.zone.set(to: "library"))
            }
            return .init(status: 500, json: "{}")
        }
        #expect(await classifier(key, zones: [.clipboard]).drain())
        #expect(StubProtocol.requests(for: key).count == 1)
        #expect(try item(original.id).classifiedAt == nil)
    }

    @Test func sensitiveResponseIsNotSaved() async throws {
        let original = try insert()
        let db = database
        let key = StubProtocol.register { _, _ in
            try db.setSensitive(true, for: [original.id])
            return StubAnswer.jev("other")
        }
        #expect(await classifier(key).drain())
        #expect(try item(original.id).category == nil)
    }

    @Test func clearAutomaticCategoriesCancelsQueuedRequests() throws {
        let original = try insert()
        let uncategorized = try insert("waiting for backfill", old: true)
        try database.saveClassification(
            category: "other", confidence: 1, model: "old", suggestion: nil, for: original.id)
        #expect(try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true) == 2)
        let token = try #require(item(original.id).classificationRequest)
        try database.clearAutomaticCategories()
        // 设置页说明清除后不会自动重新分类：还没有分类的条目也不能继续发送。
        #expect(try item(uncategorized.id).classificationRequest == nil)
        try database.saveClassification(
            category: "other", confidence: 1, model: "new", suggestion: nil,
            for: original.id, request: token)
        #expect(try item(original.id).category == nil)
        #expect(try database.itemsNeedingClassification(since: since, limit: 4).isEmpty)
    }

    @Test func requestsSurviveReopenAndWaitForExtraction() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.sqlite")
        let db = try AppDatabase.open(at: url)
        var file = Item(zone: .shelf, storage: .reference, kind: .pdf, title: "old.pdf", createdAt: .distantPast)
        file.bookmark = Data([1])
        file = try db.insert(file)
        #expect(try db.enqueueClassification(zones: all, ignoredApps: []) == 1)
        #expect(try db.itemsNeedingClassification(since: since, limit: 4).isEmpty)
        let reopened = try AppDatabase.open(at: url)
        #expect(try reopened.item(id: file.id)?.classificationRequest != nil)
        try reopened.saveExtraction("some extracted text", for: file.id)
        #expect(try reopened.itemsNeedingClassification(since: since, limit: 4).map(\.id) == [file.id])
    }

    @Test func stackRequestsCountLeavesAndPreserveManualChildren() throws {
        var stack = Item(zone: .library, kind: .file, title: "Stack")
        stack.isStack = true
        stack = try database.insert(stack)
        var child = Item(zone: .library, kind: .text, title: "child text", searchText: "child text")
        child.parentRowID = stack.rowID
        let first = try database.insert(child)
        child.id = UUID()
        let second = try database.insert(child)
        try database.setCategory("other", for: [second.id])
        #expect(try database.enqueueClassification(zones: all, ignoredApps: [], reclassify: true, ids: [stack.id]) == 1)
        #expect(try item(first.id).classificationRequest != nil)
        #expect(try item(second.id).classificationRequest == nil)
        #expect(try item(stack.id).classificationRequest == nil)
    }

    @Test func confirmedManualCategoryCanBeReplaced() async throws {
        let original = try insert(old: true)
        try database.setCategory(nil, for: [original.id])
        #expect(try database.classificationCandidates(zones: all, ignoredApps: [], reclassify: true).isEmpty)
        try database.enqueueClassification(
            zones: all, ignoredApps: [], reclassify: true,
            ids: [original.id], includeManual: true)
        let key = StubProtocol.register { _, _ in StubAnswer.jev("report_doc") }
        #expect(await classifier(key).drain())
        #expect(try item(original.id).category == "report_doc")
        #expect(try item(original.id).categorySource == .jev)
    }

    @Test func cancelledScopeRunKeepsRequestForLater() async throws {
        let original = try insert(old: true)
        try database.enqueueClassification(zones: all, ignoredApps: [])
        let key = StubProtocol.register { _, _ in
            var response = StubAnswer.jev("report_doc")
            response.delay = 1
            return response
        }
        let worker = classifier(key)
        let task = Task { await worker.drain() }
        for _ in 0..<100 where StubProtocol.requests(for: key).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(StubProtocol.requests(for: key).count == 1)
        task.cancel()
        _ = await task.value
        #expect(try item(original.id).classificationRequest != nil)
        #expect(try item(original.id).category == nil)
        let resumedKey = StubProtocol.register { _, _ in StubAnswer.jev("other") }
        #expect(await classifier(resumedKey).drain())
        #expect(try item(original.id).category == "other")
    }

    @Test func bulkPlanHandlesMultipleIDBatchesAndRechecksManualChanges() throws {
        let records = try database.writer.write { db in
            try (0..<805).map { index in
                var record = Item(zone: .library, kind: .text, title: "record \(index)", createdAt: .distantPast)
                try record.insert(db)
                return record
            }
        }
        let preview = try database.classificationCandidates(
            zones: all, ignoredApps: [], reclassify: true,
            ids: records.map(\.id) + [records[0].id, records[400].id])
        #expect(preview.count == records.count)
        #expect(Set(preview.map(\.id)) == Set(records.map(\.id)))
        try database.setCategory("other", for: [records[400].id])
        #expect(
            try database.enqueueClassification(
                zones: all, ignoredApps: [], reclassify: true,
                ids: preview.map(\.id)) == 804)
        #expect(try item(records[400].id).classificationRequest == nil)
        #expect(try database.itemsNeedingClassification(since: since, limit: 1000).count == 804)
    }

    /// PR #31：选择阶段只需要 ID 和手动分类状态，不能把完整正文带回主线程。
    @Test func candidateSelectionDoesNotRetainLongContent() throws {
        var original = Item(
            zone: .library, kind: .text, title: "Long note",
            searchText: String(repeating: "private-body-", count: 8_000))
        original = try database.insert(original)
        try database.setCategory("other", for: [original.id])
        let candidates = try database.classificationCandidates(
            zones: all, ignoredApps: [], reclassify: true, ids: [original.id], includeManual: true)
        #expect(candidates.map(\.id) == [original.id])
        #expect(candidates.first?.categorySource == .manual)
        let payload = try JSONEncoder().encode(candidates)
        #expect(payload.count < 512)
        let containsBody = String(decoding: payload, as: UTF8.self).contains("private-body-")
        #expect(!containsBody)
    }

    @Test func previewBoundsLongTextAndMatchesEstimate() throws {
        let originals = try [String(repeating: "a", count: 100_000), String(repeating: "中文", count: 50_000)].map {
            try database.insert(Item(zone: .library, kind: .text, title: "Long note", searchText: $0))
        }
        for length in [500, 4_000] {
            var visited: [Item.ID] = []
            try database.forEachClassificationPreview(zones: all, ignoredApps: [], excerptLength: length) { preview in
                visited.append(preview.id)
                #expect(preview.searchText.count == length)
                #expect(preview.bookmark == nil)
            }
            #expect(Set(visited) == Set(originals.map(\.id)))
            let plan = try ClassificationPlan(
                database: database, zones: all, ignoredApps: [], excerptLength: length)
            #expect(plan.estimatedTokens == ClassificationPlan(items: originals, excerptLength: length).estimatedTokens)
        }
    }

    @Test func previewPreservesFileExcerptsWithoutReadingFilesOrBookmarks() throws {
        let path = "/not-on-disk/" + String(repeating: "directory/", count: 100) + "document.txt"
        let body = String(repeating: "正文摘录", count: 10_000)
        var originals: [Item] = []
        for searchText in [path + "\n" + body, "\n\n" + path + "\n" + body, path, path + "\n\n"] {
            var record = Item(
                zone: .library, storage: .reference, kind: .text, title: "document.txt", searchText: searchText)
            record.bookmark = Data(repeating: 1, count: 10_000)
            record.extractedAt = .now
            originals.append(try database.insert(record))
        }
        var pending = Item(zone: .library, storage: .copy, kind: .pdf, title: "pending.pdf", searchText: path)
        pending.blobHash = "no-local-blob"
        originals.append(try database.insert(pending))

        let length = 500
        try database.forEachClassificationPreview(zones: all, ignoredApps: [], excerptLength: length) { preview in
            let original = try #require(originals.first { $0.id == preview.id })
            #expect(preview.bookmark == nil)
            #expect(preview.searchText.count <= path.count + 1 + length)
            #expect(preview.excerpt == original.excerpt.map { String($0.prefix(length)) })
        }
        let plan = try ClassificationPlan(database: database, zones: all, ignoredApps: [], excerptLength: length)
        #expect(plan.count == originals.count)
        #expect(plan.estimatedTokens == ClassificationPlan(items: originals, excerptLength: length).estimatedTokens)
        #expect(try item(originals[0].id).bookmark?.count == 10_000)
        #expect(try item(pending.id).extractedAt == nil)
    }

    @Test func previewStopsReadingWhenVisitorThrows() throws {
        for index in 0..<5 { _ = try insert("long enough note \(index)", old: true) }
        enum Stopped: Error { case expected }
        var visited = 0
        do {
            try database.forEachClassificationPreview(zones: all, ignoredApps: [], excerptLength: 500) { _ in
                visited += 1
                throw Stopped.expected
            }
            Issue.record("The preview should propagate the visitor error")
        } catch Stopped.expected {}
        #expect(visited == 1)
        // 游标出错后读取事务已释放，仍可正常入队。
        #expect(try database.enqueueClassification(zones: all, ignoredApps: []) == 5)
    }

    @Test func estimateIncludesCategoriesAndRespectsExcerptLimit() throws {
        let text = try insert(String(repeating: "中", count: 8000), old: true)
        let short = ClassificationPlan(items: [text], excerptLength: 1000)
        let long = ClassificationPlan(items: [text], excerptLength: 4000)
        #expect(short.count == 1)
        #expect(short.estimatedTokens > 1000)
        #expect(long.estimatedTokens > short.estimatedTokens)
        #expect(ClassificationPlan(items: [], excerptLength: 4000).estimatedTokens == 0)
    }
}
