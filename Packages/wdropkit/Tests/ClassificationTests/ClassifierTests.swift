import Core
import Foundation
import GRDB
import Testing

@testable import Classification

/// 自动分类的队列（PRD-03 §5）。请求由 `StubProtocol` 模拟，重试不等待。
struct ClassifierTests {
    private let database: AppDatabase
    private let since = Date.now.addingTimeInterval(-60)

    init() throws {
        database = try AppDatabase.inMemory()
    }

    private final class Statuses: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Classifier.Status] = []
        var values: [Classifier.Status] { lock.withLock { stored } }
        func append(_ status: Classifier.Status) { lock.withLock { stored.append(status) } }
    }

    private func classifier(
        key: String, threshold: Double = 0.6, ignoredApps: Set<String> = [], statuses: Statuses = Statuses(),
        waitForNetwork: @escaping @Sendable () async -> Void = {}, queuePause: Duration = .seconds(300),
        retryDelay: @escaping @Sendable (Int) -> Duration = { _ in .zero }
    ) -> Classifier {
        Classifier(
            database: database,
            client: DecisionClient(
                configuration: ClassifierConfiguration(provider: .typeSafe, apiKey: key, threshold: threshold),
                session: StubProtocol.session),
            since: since, ignoredApps: ignoredApps, onStatus: { statuses.append($0) }, retryDelay: retryDelay,
            waitForNetwork: waitForNetwork, queuePause: queuePause)
    }

    @discardableResult
    private func insert(
        _ text: String, kind: ItemKind = .text, zone: Zone = .clipboard, contentHash: String? = nil,
        sourceApp: String? = nil, isSensitive: Bool = false, createdAt: Date = .now
    ) throws -> Item {
        var item = Item(
            zone: zone, kind: kind, title: text, searchText: text, sourceApp: sourceApp, createdAt: createdAt)
        item.contentHash = contentHash
        item.isSensitive = isSensitive
        return try database.insert(item)
    }

    private func saved(_ item: Item) throws -> Item {
        try #require(try database.item(id: item.id))
    }

    // MARK: - 哪些条目分类（PRD-03 §5.1）

    @Test func classifiesNewItemsAndSkipsTheRest() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("log_error", confidence: 0.92) }
        let log = try insert("Fatal error: index out of range")
        let short = try insert("ok")
        let image = try insert("截屏.png", kind: .image)
        let sensitive = try insert("password: hunter2 and more", isSensitive: true)
        let old = try insert("before turning classification on", createdAt: since.addingTimeInterval(-3_600))

        #expect(await classifier(key: key).drain())

        let classified = try saved(log)
        #expect(classified.category == "log_error")
        #expect(classified.categorySource == .jev)
        #expect(classified.categoryConfidence == 0.92)
        #expect(classified.categoryModel == "jev-1.14.0")
        for item in [short, image, sensitive, old] {
            #expect(try saved(item).classifiedAt == nil)
        }
        #expect(StubProtocol.requests(for: key).count == 1)
    }

    /// PRD-03 §8：被忽略 App 中的条目（如从密码管理器拖进暂存的内容）永远不发送；没有来源的条目照常分类。
    @Test func ignoredAppsAreNeverSent() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("other") }
        let ignored = try insert(
            "secure note dragged from 1Password", zone: .shelf, sourceApp: "com.1password.1password")
        let allowed = try insert("Meeting notes from Notes", sourceApp: "com.apple.Notes")
        let unknown = try insert("Text without a source app")

        #expect(await classifier(key: key, ignoredApps: ["com.1password.1password"]).drain())

        #expect(try saved(ignored).classifiedAt == nil)
        #expect(try saved(allowed).classifiedAt != nil)
        #expect(try saved(unknown).classifiedAt != nil)
        #expect(StubProtocol.requests(for: key).count == 2)
        #expect(
            !StubProtocol.requests(for: key).contains {
                String(decoding: $0.body, as: UTF8.self).contains("1Password")
            })
    }

    /// 文件等正文摘录提取完再分类，发送的内容中有摘录。
    @Test func filesWaitForTheirExcerpt() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("invoice_receipt") }
        var file = Item(zone: .shelf, storage: .reference, kind: .pdf, title: "发票.pdf", searchText: "/Users/me/发票.pdf")
        file.bookmark = Data([1])
        file = try database.insert(file)

        #expect(await classifier(key: key).drain())
        #expect(StubProtocol.requests(for: key).isEmpty)

        try database.saveExtraction("发票号码 12345", for: file.id)
        #expect(await classifier(key: key).drain())

        #expect(try saved(file).category == "invoice_receipt")
        let state = try #require(StubProtocol.requests(for: key).first?.json["state"] as? [String: Any])
        #expect(state["text_excerpt"] as? String == "发票号码 12345")
        #expect(state["uti"] as? String == "com.adobe.pdf")
        // 不发送文件所在的文件夹
        #expect(
            !String(decoding: try #require(StubProtocol.requests(for: key).first?.body), as: UTF8.self).contains(
                "/Users/me"))
    }

    /// 手动设置过的条目不再自动分类，自动结果也不会覆盖它（JV-20）。
    @Test func manualCategoriesAreNeverOverwritten() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("log_error") }
        let item = try insert("This is a contract between two parties")
        try database.setCategory("contract_legal", for: [item.id])

        #expect(await classifier(key: key).drain())

        #expect(try saved(item).category == "contract_legal")
        #expect(try saved(item).categorySource == .manual)
        #expect(StubProtocol.requests(for: key).isEmpty)
    }

    /// 低于阈值时不写入分类，保存最可能的选项（PRD-03 §5.4）。
    @Test func lowConfidenceIsOnlyASuggestion() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("invoice_receipt", confidence: 0.4) }
        let item = try insert("Total due: $42.00 thank you")

        #expect(await classifier(key: key).drain())

        let result = try saved(item)
        #expect(result.category == nil)
        #expect(result.categorySource == nil)
        #expect(result.categorySuggestion == "invoice_receipt")
        #expect(result.classifiedAt != nil)
    }

    /// 内容相同的条目已有自动分类时直接复用，不再请求。
    @Test func sameContentReusesTheResult() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("source_code") }
        let first = try insert("print(\"hello world\")", contentHash: "same")
        #expect(await classifier(key: key).drain())
        var copy = Item(zone: .shelf, kind: .text, title: "copy", searchText: "print(\"hello world\")")
        copy.contentHash = "same"
        let second = try database.insert(copy)

        #expect(await classifier(key: key).drain())

        #expect(try saved(first).category == "source_code")
        #expect(try saved(second).category == "source_code")
        #expect(StubProtocol.requests(for: key).count == 1)
    }

    // MARK: - 失败与重试（PRD-03 §5.5）

    /// 保存成功结果或失败标记遇到数据库错误时，都只重试保存，不重新发送请求。
    @Test(arguments: [false, true])
    func failedDatabaseSaveRetainsTheResponse(rejectedRequest: Bool) async throws {
        let key = StubProtocol.register { _, _ in
            rejectedRequest ? StubProtocol.Response(status: 422, json: "{}") : StubAnswer.jev("meeting_notes")
        }
        let item = try insert("Meeting notes worth classifying")
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_classification_save BEFORE UPDATE ON item WHEN NEW.classifiedAt IS NOT NULL
                    BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END
                    """)
        }
        let statuses = Statuses()
        let worker = classifier(key: key, statuses: statuses, queuePause: .milliseconds(25))
        let task = Task { await worker.drain() }
        defer { task.cancel() }
        for _ in 0..<100 where !statuses.values.contains(.serviceError) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(statuses.values.contains(.serviceError))
        // 跨过几次保存重试，网络请求数仍应为 1。
        try await Task.sleep(for: .milliseconds(100))
        #expect(StubProtocol.requests(for: key).count == 1)
        #expect(try saved(item).classifiedAt == nil)
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_classification_save") }

        #expect(await task.value)
        #expect(StubProtocol.requests(for: key).count == 1)
        #expect(try saved(item).classifiedAt != nil)
        #expect(try saved(item).category == (rejectedRequest ? nil : "meeting_notes"))
    }

    enum PendingInvalidation: CaseIterable {
        case deleted, manuallyClassified, sensitive

        func apply(to item: Item, in database: AppDatabase) throws {
            switch self {
            case .deleted: try database.markDeleted([item.id])
            case .manuallyClassified: try database.setCategory("invoice_receipt", for: [item.id])
            case .sensitive: try database.setSensitive(true, for: [item.id])
            }
        }
    }

    /// JV-20、PRD-03 §5.5：写入失败后失效的条目不再进入批次，空队列也必须忘掉旧响应。
    /// 恢复同一条目后应取得新结果，而不是复用此前一直留在内存中的结果。
    @Test(arguments: PendingInvalidation.allCases, [false, true])
    func invalidPendingSaveIsDiscardedWhenQueueEmpties(
        invalidation: PendingInvalidation, observesBacklog: Bool
    ) async throws {
        let requests = Counter()
        let key = StubProtocol.register { _, _ in
            StubAnswer.jev(requests.increment() == 0 ? "meeting_notes" : "source_code")
        }
        let item = try insert("Meeting notes worth classifying")
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_classification_save BEFORE UPDATE ON item WHEN NEW.classifiedAt IS NOT NULL
                    BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END
                    """)
        }
        let statuses = Statuses()
        let worker = classifier(key: key, statuses: statuses)
        let failedSave = Task { await worker.drain() }
        defer { failedSave.cancel() }
        for _ in 0..<100 where !statuses.values.contains(.serviceError) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(statuses.values.contains(.serviceError))
        failedSave.cancel()
        #expect(await failedSave.value)
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_classification_save") }
        try invalidation.apply(to: item, in: database)
        #expect(try database.itemsNeedingClassification(since: since, limit: 1).isEmpty)

        if observesBacklog {
            let observation = Task { await worker.run() }
            defer { observation.cancel() }
            for _ in 0..<100 where statuses.values.last != .normal {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(statuses.values.last == .normal)
            observation.cancel()
            await observation.value
        } else {
            #expect(await worker.drain())
        }
        #expect(requests.value == 1)

        // 恢复原状态且保留同一个 ID / 请求版本，避免版本变化先行清理旧响应，掩盖空队列的清理遗漏。
        try await database.writer.write { db in try item.update(db) }
        #expect(await worker.drain())
        #expect(requests.value == 2)
        #expect(try saved(item).category == "source_code")
    }

    @Test func invalidKeyStopsTheQueue() async throws {
        let key = StubProtocol.register { _, _ in StubProtocol.Response(status: 401, json: "{}") }
        let item = try insert("Something worth classifying")
        let statuses = Statuses()

        #expect(await !classifier(key: key, statuses: statuses).drain())

        #expect(statuses.values.last == .invalidKey)
        #expect(try saved(item).classifiedAt == nil)
    }

    @Test func rateLimitsAreRetried() async throws {
        let attempts = Counter()
        let key = StubProtocol.register { _, _ in
            attempts.increment() < 2
                ? StubProtocol.Response(status: 429, json: "{}") : StubAnswer.jev("meeting_notes")
        }
        let item = try insert("Meeting notes: launch on Friday")

        #expect(await classifier(key: key).drain())

        #expect(try saved(item).category == "meeting_notes")
        #expect(StubProtocol.requests(for: key).count == 3)
    }

    /// 超出上下文长度时缩短正文摘录，重试一次。
    @Test func tooLongContextIsShortened() async throws {
        let key = StubProtocol.register { _, body in
            let excerpt =
                ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["state"] as? [String: Any])?[
                    "text_excerpt"] as? String ?? ""
            return excerpt.count > 1_000
                ? StubProtocol.Response(status: 400, json: #"{"detail": "context length exceeded"}"#)
                : StubAnswer.jev("paper_book")
        }
        let item = try insert(String(repeating: "Chapter one. ", count: 300))

        #expect(await classifier(key: key).drain())

        #expect(try saved(item).category == "paper_book")
        #expect(StubProtocol.requests(for: key).count == 2)
    }

    /// 400 / 422：这个条目标记为分类失败，不再重试。
    @Test func badRequestsAreNotRetried() async throws {
        let key = StubProtocol.register { _, _ in StubProtocol.Response(status: 422, json: #"{"detail": []}"#) }
        let item = try insert("Something worth classifying")

        #expect(await classifier(key: key).drain())

        #expect(try saved(item).category == nil)
        #expect(try saved(item).classifiedAt != nil)
        #expect(StubProtocol.requests(for: key).count == 1)
    }

    /// 模型名称或服务地址不对时队列停下，条目不标记为失败，改好配置后还能分类。
    @Test func misconfigurationKeepsItemsQueued() async throws {
        let key = StubProtocol.register { _, _ in StubProtocol.Response(status: 404, json: "Not Found") }
        let item = try insert("Something worth classifying")
        let statuses = Statuses()
        let task = Task { await classifier(key: key, statuses: statuses).drain() }
        for _ in 0..<100 where !statuses.values.contains(.serviceError) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()

        #expect(statuses.values.contains(.serviceError))
        #expect(try saved(item).classifiedAt == nil)
    }

    /// D-34：一个条目一直出错、同一批中其他条目成功时，重试 5 次后只把它标记为分类失败，
    /// 之后不再请求，也不暂停整个队列。
    @Test(.timeLimit(.minutes(1)))
    func oneFailingItemIsMarkedFailedWhileOthersSucceed() async throws {
        let key = StubProtocol.register { _, body in
            String(decoding: body, as: UTF8.self).contains("poison")
                ? StubProtocol.Response(status: 500, json: "{}") : StubAnswer.jev("log_error")
        }
        let poison = try insert("poison item that the service can't handle")
        let normal = try insert("Fatal error: index out of range")
        let statuses = Statuses()

        #expect(await classifier(key: key, statuses: statuses, queuePause: .milliseconds(20)).drain())

        #expect(try saved(poison).classifiedAt != nil)
        #expect(try saved(poison).category == nil)
        #expect(try saved(normal).category == "log_error")
        #expect(requests(for: key, containing: "poison").count == Classifier.maximumRetries + 1)
        // 同一批中有请求成功，说明服务正常，不需要测试请求
        #expect(StubProtocol.requests(for: key).count == Classifier.maximumRetries + 2)
        #expect(!statuses.values.contains(.serviceError))
    }

    /// D-34：只有这一个条目出错时，用不含条目内容的测试请求确认服务正常，再把它标记为分类失败。
    /// 错误说明碰巧提到 model 的 4xx 不重试，同样由测试请求判断。
    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (500, "{}", Classifier.maximumRetries + 1),
            (400, #"{"error": "unsupported input for this model"}"#, 1),
        ])
    func aLoneFailingItemIsCheckedWithATestRequest(status: Int, body: String, attempts: Int) async throws {
        let key = StubProtocol.register { _, request in
            String(decoding: request, as: UTF8.self).contains("poison")
                ? StubProtocol.Response(status: status, json: body) : StubAnswer.jev("other")
        }
        let poison = try insert("poison item that the service can't handle")

        #expect(await classifier(key: key, queuePause: .milliseconds(20)).drain())

        #expect(try saved(poison).classifiedAt != nil)
        #expect(try saved(poison).category == nil)
        let recorded = StubProtocol.requests(for: key)
        #expect(requests(for: key, containing: "poison").count == attempts)
        #expect(recorded.count == attempts + 1)
        #expect(String(decoding: try #require(recorded.last?.body), as: UTF8.self).contains("Connection test"))
    }

    /// 服务整体出错时（测试请求也失败）暂停队列，条目不标记为失败，服务恢复后再分类。
    @Test func serverOutagesKeepItemsQueued() async throws {
        let key = StubProtocol.register { _, _ in StubProtocol.Response(status: 503, json: "{}") }
        let item = try insert("Something worth classifying")
        let statuses = Statuses()
        let task = Task { await classifier(key: key, statuses: statuses).drain() }
        for _ in 0..<100 where !statuses.values.contains(.serviceError) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        _ = await task.value

        #expect(statuses.values.contains(.serviceError))
        #expect(try saved(item).classifiedAt == nil)
        // 首次请求、5 次重试和 1 个测试请求
        #expect(StubProtocol.requests(for: key).count == Classifier.maximumRetries + 2)
    }

    /// JV-06：配置变化时 App 停掉旧队列，进行中的请求被取消，不能报告「服务不可用」。
    @Test func cancellingTheQueueReportsNoStatus() async throws {
        let key = StubProtocol.register { _, _ in
            var answer = StubAnswer.jev("log_error")
            answer.delay = 5
            return answer
        }
        let item = try insert("Something worth classifying")
        let statuses = Statuses()
        let task = Task { await classifier(key: key, statuses: statuses).drain() }
        for _ in 0..<100 where StubProtocol.requests(for: key).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()

        #expect(await task.value)
        #expect(statuses.values.isEmpty)
        #expect(try saved(item).classifiedAt == nil)
    }

    private func requests(for key: String, containing text: String) -> [StubProtocol.Recorded] {
        StubProtocol.requests(for: key).filter { String(decoding: $0.body, as: UTF8.self).contains(text) }
    }

    /// 断网时暂停，网络恢复后继续。
    @Test func offlineWaitsForTheNetwork() async throws {
        let isOnline = Counter()
        let key = StubProtocol.register { _, _ in
            guard isOnline.value > 0 else { throw URLError(.notConnectedToInternet) }
            return StubAnswer.jev("article_link")
        }
        let item = try insert("https://example.com/blog/post", kind: .link)
        let statuses = Statuses()

        #expect(await classifier(key: key, statuses: statuses, waitForNetwork: { _ = isOnline.increment() }).drain())

        #expect(statuses.values.contains(.offline))
        #expect(statuses.values.last == .normal)
        #expect(try saved(item).category == "article_link")
    }

    @Test(arguments: [
        URLError.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut, .networkConnectionLost,
    ])
    func unreachableServicesBackOffAndStopRetrying(code: URLError.Code) async throws {
        let key = StubProtocol.register { _, _ in throw URLError(code) }
        let item = try insert("Something worth classifying")
        let statuses = Statuses()
        let delays = Counter()
        let networkWaits = Counter()
        let worker = classifier(
            key: key, statuses: statuses, waitForNetwork: { _ = networkWaits.increment() },
            retryDelay: { _ in
                _ = delays.increment()
                return .milliseconds(15)
            })
        let task = Task { await worker.drain() }
        defer { task.cancel() }
        for _ in 0..<150 where !statuses.values.contains(.serviceError) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(statuses.values.contains(.serviceError))
        try await Task.sleep(for: .milliseconds(40))
        #expect(StubProtocol.requests(for: key).count == Classifier.maximumRetries + 1)
        #expect(delays.value == Classifier.maximumRetries)
        #expect(networkWaits.value == 0)
        #expect(try saved(item).classifiedAt == nil)
        task.cancel()
        _ = await task.value
    }

    @Test func offlineErrorsWithAnOnlineMonitorStillBackOff() async throws {
        let key = StubProtocol.register { _, _ in throw URLError(.notConnectedToInternet) }
        try insert("Something worth classifying")
        let delays = Counter()
        let worker = classifier(
            key: key,
            retryDelay: { _ in
                _ = delays.increment()
                return .milliseconds(15)
            })
        let task = Task { await worker.drain() }
        defer { task.cancel() }
        for _ in 0..<150 where StubProtocol.requests(for: key).count < Classifier.maximumRetries + 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(StubProtocol.requests(for: key).count == Classifier.maximumRetries + 1)
        #expect(delays.value == Classifier.maximumRetries)
        task.cancel()
        _ = await task.value
    }

    // MARK: - 清除（JV-08）

    @Test func clearingKeepsManualCategories() throws {
        let automatic = try insert("automatic one")
        let manual = try insert("manual one")
        try database.saveClassification(
            category: "other", confidence: 0.9, model: "jev-1.14.0", suggestion: nil, for: automatic.id)
        try database.setCategory("resume", for: [manual.id])

        #expect(try database.clearAutomaticCategories() == 1)

        #expect(try saved(automatic).category == nil)
        // 清除后不会自动重新分类
        #expect(try saved(automatic).classifiedAt != nil)
        #expect(try saved(manual).category == "resume")
    }

    // MARK: - 用量统计（JV-11、D-48）

    private func usage() throws -> ClassificationUsage {
        try database.classificationUsage(provider: DecisionProvider.typeSafe.rawValue)
    }

    /// 每个成功的请求都计入；复用相同内容的结果没有发请求，不计入。
    @Test func answeredRequestsAreCounted() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("log_error") }
        try insert("Fatal error: index out of range", contentHash: "log")
        try insert("Meeting notes for Monday")
        #expect(await classifier(key: key).drain())
        try insert("Fatal error: index out of range", zone: .shelf, contentHash: "log")

        #expect(await classifier(key: key).drain())

        #expect(StubProtocol.requests(for: key).count == 2)
        #expect(try usage() == ClassificationUsage(requests: 2, inputTokens: 240))
    }

    /// 被拒绝的请求没有用量；确认服务正常时发出的测试请求同样计费。
    @Test(.timeLimit(.minutes(1)))
    func rejectedRequestsAreNotCountedButTestRequestsAre() async throws {
        let key = StubProtocol.register { _, body in
            String(decoding: body, as: UTF8.self).contains("poison")
                ? StubProtocol.Response(status: 400, json: #"{"error": "unsupported input for this model"}"#)
                : StubAnswer.jev("other")
        }
        try insert("poison item that the service can't handle")

        #expect(await classifier(key: key, queuePause: .milliseconds(20)).drain())

        #expect(StubProtocol.requests(for: key).count == 2)
        #expect(try usage() == ClassificationUsage(requests: 1, inputTokens: 120))
    }

    /// D-48：OpenAI Decisions API 没有公开价格，不统计用量。
    @Test func openAIUsageIsNotRecorded() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.openAI("other") }
        let item = try insert("Something worth classifying")
        let worker = Classifier(
            database: database,
            client: DecisionClient(
                configuration: ClassifierConfiguration(provider: .openAI, apiKey: key), session: StubProtocol.session),
            since: since, retryDelay: { _ in .zero }, waitForNetwork: {})

        #expect(await worker.drain())

        #expect(try saved(item).category == "other")
        #expect(try database.classificationUsage(provider: DecisionProvider.openAI.rawValue) == ClassificationUsage())
        #expect(try usage() == ClassificationUsage())
    }

    /// PRD-03 §3：Jev 输入每百万 tokens $0.042，输出免费。
    @Test func estimatedCostUsesTheJevPrice() throws {
        let usage = ClassificationUsage(requests: 10, inputTokens: 2_500_000, unreportedRequests: 1)
        #expect(DecisionProvider.typeSafe.estimatedCost(of: usage) == Decimal(string: "0.105"))
        #expect(DecisionProvider.typeSafe.tracksUsage)
        #expect(DecisionProvider.openAI.estimatedCost(of: usage) == nil)
        #expect(!DecisionProvider.openAI.tracksUsage)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        /// 返回加 1 之前的值。
        func increment() -> Int {
            lock.withLock {
                defer { count += 1 }
                return count
            }
        }
    }
}
