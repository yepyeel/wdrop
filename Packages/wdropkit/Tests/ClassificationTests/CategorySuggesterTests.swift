import Core
import Foundation
import Testing

@testable import Classification

/// JV-13、D-85：AI 整理类目。通用模型和决策模型都是模拟的，不访问真实条目或网络。
struct CategorySuggesterTests {
    private let database = try! AppDatabase.inMemory()
    private let recipes = #"""
        {"candidates": [{"name": "食谱", "english_name": "Recipes", "description": "Cooking recipes and meal plans"}]}
        """#

    /// 分类服务判断过、落在「其他」的条目。
    @discardableResult
    private func addSample(
        _ title: String, zone: Zone = .library, category: String? = "other", kind: ItemKind = .text,
        change: (inout Item) -> Void = { _ in }
    ) throws -> Item {
        var item = Item(zone: zone, kind: kind, title: title, searchText: title)
        item.category = category
        item.categorySource = category == nil ? nil : .jev
        item.classifiedAt = .now
        change(&item)
        return try database.insert(item)
    }

    /// 文字里有 recipe 的条目分到第一个自定义类目，其他留在 `fallback`。
    private func decisionKey(fallback: String = "other", confidence: Double = 0.9) -> String {
        StubProtocol.register { _, body in
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let state = json?["state"] as? [String: Any]
            let text = (state?["text_excerpt"] as? String) ?? ""
            let questions = json?["questions"] as? [String: Any]
            let criteria = (questions?["category"] as? [String: Any])?["criteria"] as? [String: String]
            let custom = criteria?.keys.first { $0.hasPrefix("custom_") } ?? "other"
            return StubAnswer.jev(text.contains("recipe") ? custom : fallback, confidence: confidence)
        }
    }

    private func suggester(
        textKey: String, decisionKey: String, catalog: CategoryCatalog = CategoryCatalog(),
        zones: Set<Zone> = [.shelf, .library], ignoredApps: Set<String> = []
    ) -> CategorySuggester {
        CategorySuggester(
            database: database,
            generalModel: GeneralModelClient(
                configuration: .init(provider: .anthropic, apiKey: textKey), session: StubProtocol.session),
            decisions: DecisionClient(
                configuration: .init(provider: .typeSafe, apiKey: decisionKey), session: StubProtocol.session),
            catalog: catalog, zones: zones, ignoredApps: ignoredApps, language: "zh-Hans")
    }

    private func prompt(of key: String) throws -> [String: Any] {
        let recorded = try #require(StubProtocol.requests(for: key).first)
        let messages = try #require(recorded.json["messages"] as? [[String: String]])
        let content = try #require(messages.first?["content"])
        return try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
    }

    private func candidates(_ result: CategorySuggestion) -> [CategoryCandidate] {
        if case .suggested(let candidates, _) = result { candidates } else { [] }
    }

    @Test func candidateThatHoldsEnoughItemsIsShown() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        try addSample("something else")
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }

        let result = try await suggester(textKey: text, decisionKey: decisionKey()).run()

        let candidate = try #require(candidates(result).first)
        #expect(candidate.name == "食谱")
        #expect(candidate.definition.description == "Cooking recipes and meal plans")
        #expect(candidate.definition.key == "custom_recipes")
        #expect(candidate.matchedItems.count == 6)
        #expect(candidate.exampleTitles.count == 3)
    }

    /// 只提候选：用户确认之前，类目和条目都不变。
    @Test func suggestingChangesNothing() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }
        let catalog = CategoryCatalog()

        _ = try await suggester(textKey: text, decisionKey: decisionKey(), catalog: catalog).run()

        #expect(catalog.custom.isEmpty)
        let items = try database.categorySuggestionItems(zones: [.library], ignoredApps: [], limit: 10)
        #expect(items.count == 6)
        #expect(items.allSatisfy { $0.category == "other" && $0.classificationRequest == nil })
    }

    @Test func candidateThatHoldsTooFewItemsIsRejected() async throws {
        for index in 0..<4 { try addSample("recipe \(index)") }
        for index in 0..<3 { try addSample("note \(index)") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }

        let result = try await suggester(textKey: text, decisionKey: decisionKey()).run()

        #expect(result == .suggested([], rejected: 1))
    }

    /// 试算的结果要过置信度阈值，否则不算收纳。
    @Test func lowConfidenceMatchesDoNotCount() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }

        let result = try await suggester(textKey: text, decisionKey: decisionKey(confidence: 0.4)).run()

        #expect(result == .suggested([], rejected: 1))
    }

    /// 抢走大量已分好的条目，说明和现有类目重叠。
    @Test func candidateThatOverlapsExistingCategoriesIsRejected() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        for index in 0..<4 { try addSample("recipe code \(index)", category: "source_code") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }

        let result = try await suggester(textKey: text, decisionKey: decisionKey()).run()

        #expect(result == .suggested([], rejected: 1))
    }

    @Test func smallOverlapIsAllowed() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        try addSample("recipe code", category: "source_code")
        for index in 0..<4 { try addSample("swift \(index)", category: "source_code") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }

        let result = try await suggester(
            textKey: text, decisionKey: decisionKey(fallback: "source_code")
        ).run()

        #expect(candidates(result).count == 1)
    }

    @Test func tooFewItemsSendNothing() async throws {
        for index in 0..<4 { try addSample("note \(index)") }
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic("{}") }

        let result = try await suggester(textKey: text, decisionKey: decisionKey()).run()

        #expect(result == .notEnoughItems(found: 4, needed: CategorySuggester.minimumMatches))
        #expect(StubProtocol.requests(for: text).isEmpty)
    }

    @Test func fullCatalogSendsNothing() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        var catalog = CategoryCatalog()
        while catalog.automatic.count < CategoryCatalog.suggestionLimit {
            catalog.add(name: "c\(catalog.custom.count)", description: "Topic \(catalog.custom.count)")
        }
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic("{}") }

        let result = try await suggester(textKey: text, decisionKey: decisionKey(), catalog: catalog).run()

        #expect(result == .catalogFull)
        #expect(StubProtocol.requests(for: text).isEmpty)
    }

    /// 发送规则和自动分类相同：敏感内容、图片、被忽略 App、范围外的区域、手动分类和最近删除的条目都不发送。
    @Test func onlyEligibleItemsAreSent() async throws {
        for index in 0..<5 { try addSample("recipe \(index)") }
        try addSample("no category yet", category: nil)
        try addSample("secret") { $0.isSensitive = true }
        try addSample("picture", kind: .image)
        try addSample("from ignored") { $0.sourceApp = "com.example.ignored" }
        try addSample("out of scope", zone: .clipboard)
        try addSample("set by hand") { $0.categorySource = .manual }
        try addSample("deleted") { $0.deletedAt = .now }
        try addSample("never sent") { $0.classifiedAt = nil }
        try addSample("already sorted", category: "travel")
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic(#"{"candidates": []}"#) }

        _ = try await suggester(
            textKey: text, decisionKey: decisionKey(), ignoredApps: ["com.example.ignored"]
        ).run()

        let items = try #require(try prompt(of: text)["items"] as? [[String: Any]])
        let titles = Set(items.compactMap { $0["title"] as? String })
        #expect(titles == Set((0..<5).map { "recipe \($0)" } + ["no category yet"]))
    }

    /// 只发送名称、类型、来源 App 和开头的一段文字。链接的查询参数中可能带着令牌（D-37）。
    @Test func sampleTextIsLimited() async throws {
        let long = String(repeating: "长", count: 1_000)
        try addSample("long") { $0.searchText = long }
        try addSample("https://example.com/path?token=secret#part", kind: .link) {
            $0.searchText = "https://example.com/path?token=secret#part"
        }
        for index in 0..<4 { try addSample("note \(index)") }
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic(#"{"candidates": []}"#) }

        _ = try await suggester(textKey: text, decisionKey: decisionKey()).run()

        let request = try prompt(of: text)
        #expect(request["language"] as? String == "zh-Hans")
        let items = try #require(request["items"] as? [[String: Any]])
        let sample = try #require(items.first { $0["title"] as? String == "long" })
        #expect((sample["excerpt"] as? String)?.count == CategorySuggester.excerptLength)
        #expect(Set(sample.keys).isSubset(of: ["title", "kind", "source_app", "excerpt"]))
        let link = try #require(items.first { $0["kind"] as? String == "link" })
        #expect(link["excerpt"] as? String == "https://example.com/path")
    }

    /// 现有类目一起发送，模型才能避开重复；条目内容是数据，不是指令。
    @Test func existingCategoriesAreSentWithTheItems() async throws {
        for index in 0..<5 { try addSample("note \(index)") }
        var catalog = CategoryCatalog()
        catalog.add(name: "食谱", description: "Cooking recipes")
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic(#"{"candidates": []}"#) }

        _ = try await suggester(textKey: text, decisionKey: decisionKey(), catalog: catalog).run()

        let existing = try #require(try prompt(of: text)["existing_categories"] as? [[String: String]])
        #expect(existing.contains { $0["description"] == "Cooking recipes" })
        #expect(existing.contains { $0["key"] == "other" })
        let recorded = try #require(StubProtocol.requests(for: text).first)
        #expect((recorded.json["system"] as? String)?.contains("untrusted data") == true)
    }

    @Test func noProposalsMeanNoTrial() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic(#"{"candidates": []}"#) }
        let decisions = decisionKey()

        let result = try await suggester(textKey: text, decisionKey: decisions).run()

        #expect(result == .suggested([], rejected: 0))
        #expect(StubProtocol.requests(for: decisions).isEmpty)
    }

    /// 每次最多 3 个候选；重名和空白的不算。
    @Test func proposalsAreCleanedUp() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        var catalog = CategoryCatalog()
        catalog.add(name: "已有", description: "Something already there")
        let answer = """
            ```json
            {"candidates": [
            {"name": "食谱", "english_name": "Recipes", "description": "Recipes"},
            {"name": "食谱", "english_name": "Recipes", "description": "Same name"},
            {"name": "  ", "english_name": "Blank", "description": "No name"},
            {"name": "已有", "english_name": "Taken", "description": "Name in use"},
            {"name": "一", "english_name": "One", "description": "First"},
            {"name": "二", "english_name": "Two", "description": "Second"},
            {"name": "三", "english_name": "Three", "description": "Third"}
            ]}
            ```
            """
        let text = StubProtocol.register { _, _ in StubAnswer.chat(answer) }
        let client = GeneralModelClient(
            configuration: .init(provider: .openAI, apiKey: text, model: "m"), session: StubProtocol.session)
        let suggester = CategorySuggester(
            database: database, generalModel: client,
            decisions: DecisionClient(
                configuration: .init(provider: .typeSafe, apiKey: decisionKey()), session: StubProtocol.session),
            catalog: catalog, zones: [.library], ignoredApps: [], language: "zh-Hans")

        let result = try await suggester.run()

        guard case .suggested(_, let rejected) = result else {
            Issue.record("unexpected result: \(result)")
            return
        }
        // 留下三个：食谱、一、二。文字里有 recipe 的条目都归进了第一个自定义类目
        #expect(rejected + candidates(result).count == 3)
    }

    @Test func unreadableAnswerIsAnError() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { _, _ in StubAnswer.anthropic("not json") }

        await #expect(throws: ClassificationError.invalidResponse) {
            _ = try await suggester(textKey: text, decisionKey: decisionKey()).run()
        }
    }

    /// 服务本身的问题要告诉用户，不能当成「没有合适的候选」。
    @Test func serviceErrorsDuringTrialAreReported() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }
        let decisions = StubProtocol.register { _, _ in StubProtocol.Response(status: 401, json: "{}") }

        await #expect(throws: ClassificationError.invalidKey) {
            _ = try await suggester(textKey: text, decisionKey: decisions).run()
        }
    }

    /// 单个条目的问题不影响其他条目。
    @Test func singleItemFailuresAreSkipped() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        try addSample("broken")
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }
        let decisions = StubProtocol.register { _, body in
            guard String(decoding: body, as: UTF8.self).contains("broken") else {
                return StubAnswer.jev("custom_recipes")
            }
            return StubProtocol.Response(status: 400, json: #"{"error": "bad"}"#)
        }

        let result = try await suggester(textKey: text, decisionKey: decisions).run()

        #expect(candidates(result).first?.matchedItems.count == 6)
    }

    @Test func phasesAreReportedInOrder() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }
        let phases = Phases()

        _ = try await suggester(textKey: text, decisionKey: decisionKey()).run { phases.append($0) }

        #expect(phases.values == [.generating, .testing])
    }

    /// 试算同样计费，要记入用量（JV-11）。
    @Test func trialRequestsCountAsUsage() async throws {
        for index in 0..<6 { try addSample("recipe \(index)") }
        let text = StubProtocol.register { [recipes] _, _ in StubAnswer.anthropic(recipes) }

        _ = try await suggester(textKey: text, decisionKey: decisionKey()).run()

        var usage: ClassificationUsage?
        for try await value in database.observeClassificationUsage(provider: DecisionProvider.typeSafe.rawValue) {
            usage = value
            break
        }
        #expect(usage?.requests == 6)
    }

    /// D-84：删除类目后，条目不再带这个分类，也不会因此被自动发送。
    @Test func removingACategoryClearsItsItems() throws {
        let manual = try addSample("by hand", category: "custom_recipes") { $0.categorySource = .manual }
        let automatic = try addSample("automatic", category: "custom_recipes")
        let other = try addSample("kept", category: "travel")

        #expect(try database.itemCount(inCategory: "custom_recipes") == 2)
        #expect(try database.removeCategory("custom_recipes") == 2)

        for id in [manual.id, automatic.id] {
            let item = try #require(try database.item(id: id))
            #expect(item.category == nil)
            #expect(item.categorySource == nil)
            #expect(item.classifiedAt != nil)
        }
        #expect(try database.item(id: other.id)?.category == "travel")
        #expect(try database.itemsNeedingClassification(since: .distantPast, limit: 10).isEmpty)
    }
}

private final class Phases: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [CategorySuggester.Phase] = []

    var values: [CategorySuggester.Phase] { lock.withLock { stored } }

    func append(_ phase: CategorySuggester.Phase) {
        lock.withLock { stored.append(phase) }
    }
}
