import Foundation
import Testing

@testable import Classification

/// 分类服务的请求和响应（PRD-03 §3、§5.3、§5.5，D-32）。
struct DecisionClientTests {
    private let state = ClassificationState(
        name: "error.log", kind: "document", uti: "public.log", sizeBytes: 512, sourceApp: "Terminal",
        textExcerpt: "Fatal error: index out of range")

    private func client(_ provider: DecisionProvider, key: String, baseURL: URL? = nil) -> DecisionClient {
        DecisionClient(
            configuration: ClassifierConfiguration(provider: provider, apiKey: key, baseURL: baseURL),
            session: StubProtocol.session)
    }

    /// PRD-03 §5.2：文件的摘录在提取时最多 4,000 个字，设置得更长时按这个上限，文字和文件一致。
    @Test func excerptLengthIsCappedAtTheExtractionLimit() {
        #expect(ClassifierConfiguration(provider: .typeSafe, apiKey: "k", excerptLength: 8_000).excerptLength == 4_000)
        #expect(ClassifierConfiguration(provider: .typeSafe, apiKey: "k", excerptLength: 2_000).excerptLength == 2_000)
    }

    // MARK: - TypeSafe Jev

    @Test func jevRequestMatchesTheSystemOneAPI() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("log_error") }

        let decision = try await client(.typeSafe, key: key).decide(state)

        let recorded = try #require(StubProtocol.requests(for: key).first)
        #expect(recorded.request.url?.absoluteString == "https://api.typesafe.ai/v1/systemone")
        #expect(recorded.request.httpMethod == "POST")
        #expect(recorded.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
        let json = recorded.json
        #expect(json["model"] as? String == "jev-latest")
        let sent = try #require(json["state"] as? [String: Any])
        #expect(sent["name"] as? String == "error.log")
        #expect(sent["size_bytes"] as? Int == 512)
        #expect(sent["text_excerpt"] as? String == "Fatal error: index out of range")
        #expect(sent["page_count"] == nil)
        let question = try #require((json["questions"] as? [String: Any])?["category"] as? [String: Any])
        #expect(question["type"] as? String == "choice")
        let criteria = try #require(question["criteria"] as? [String: String])
        #expect(criteria.count == Categories.automatic.count)
        #expect(criteria["other"] == "Anything that does not fit the other categories")
        // D-33、D-81：图片不分类，只适用于图片的类目不发送
        #expect(Categories.imageOnly.allSatisfy { criteria[$0] == nil })

        #expect(decision == Decision(choice: "log_error", confidence: 0.9, model: "jev-1.14.0", inputTokens: 120))
    }

    // MARK: - OpenAI Decisions API

    @Test func openAIRequestMatchesTheDecisionsAPI() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.openAI("log_error", confidence: 0.81) }

        let decision = try await client(.openAI, key: key).decide(state)

        let recorded = try #require(StubProtocol.requests(for: key).first)
        #expect(recorded.request.url?.absoluteString == "https://api.openai.com/v1/decisions")
        let json = recorded.json
        #expect(json["model"] as? String == "gpt-6-luna")
        // `input` 是同样内容的 JSON 字符串
        let input = try #require(json["input"] as? String)
        let sent = try #require(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        #expect(sent["text_excerpt"] as? String == "Fatal error: index out of range")
        let question = try #require((json["questions"] as? [[String: Any]])?.first)
        #expect(question["name"] as? String == "category")
        let choices = try #require(question["choices"] as? [[String: String]])
        #expect(choices.map { $0["value"] } == Categories.automatic.map(\.key))

        #expect(decision.choice == "log_error")
        #expect(decision.confidence == 0.81)
        #expect(decision.model == "gpt-6-luna-2026-10-01")
    }

    /// Azure OpenAI 填资源的地址，后面接 `/decisions`。
    @Test func azureUsesTheResourceAddress() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.openAI("other") }
        let base = URL(string: "https://contoso.openai.azure.com/openai/v1")!

        _ = try await client(.openAI, key: key, baseURL: base).decide(state)

        #expect(
            StubProtocol.requests(for: key).first?.request.url?.absoluteString
                == "https://contoso.openai.azure.com/openai/v1/decisions")
    }

    @Test func refusalIsAnError() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(
                json: #"{"model": "gpt-6-luna", "answers": [{"type": "refusal", "name": "category"}]}"#)
        }
        await #expect(throws: ClassificationError.refused) { try await client(.openAI, key: key).decide(state) }
    }

    @Test func unknownChoiceIsInvalid() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("not_a_category") }
        await #expect(throws: ClassificationError.invalidResponse) {
            try await client(.typeSafe, key: key).decide(state)
        }
    }

    // MARK: - 真实响应核对样本

    /// 两个服务真实返回的结构，只截短了概率列表：Jev 的 `usage` 带 `output_tokens`；
    /// OpenAI 的 `probabilities` 是数组，`usage` 带嵌套的明细，`model` 不带日期版本。
    @Test(arguments: [
        (
            DecisionProvider.typeSafe,
            #"""
            {"answers": {"category": {"choice": "invoice_receipt", "confidence": 1,
             "probabilities": {"invoice_receipt": 1, "other": 0}, "type": "choice"}},
             "model": "jev-1.14.0", "usage": {"input_tokens": 985, "output_tokens": 205}}
            """#, "jev-1.14.0", 985
        ),
        (
            DecisionProvider.openAI,
            #"""
            {"answers": [{"choice": "invoice_receipt", "confidence": 1, "name": "category",
             "probabilities": [{"probability": 1, "value": "invoice_receipt"}, {"probability": 0, "value": "other"}],
             "type": "choice"}], "model": "gpt-6-luna",
             "usage": {"input_tokens": 581, "input_tokens_details": {"cache_write_tokens": 0, "cached_tokens": 0},
             "output_tokens": 0, "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 581}}
            """#, "gpt-6-luna", 581
        ),
    ])
    func realResponsesAreUnderstood(provider: DecisionProvider, json: String, model: String, tokens: Int)
        async throws
    {
        let key = StubProtocol.register { _, _ in StubProtocol.Response(json: json) }

        let decision = try await client(provider, key: key).decide(state)

        #expect(decision == Decision(choice: "invoice_receipt", confidence: 1, model: model, inputTokens: tokens))
    }

    // MARK: - 失败（PRD-03 §5.5）

    @Test func httpErrorsMapToTheQueueRules() async throws {
        let cases: [(StubProtocol.Response, ClassificationError)] = [
            (.init(status: 401, json: #"{"detail": "Invalid API key"}"#), .invalidKey),
            (.init(status: 403, json: "{}"), .invalidKey),
            (.init(status: 429, headers: ["Retry-After": "3"], json: "{}"), .rateLimited(retryAfter: 3)),
            (.init(status: 503, json: "{}"), .server(status: 503)),
            (.init(status: 400, json: #"{"detail": "Request exceeds the maximum context length"}"#), .contextTooLong),
            (
                .init(status: 422, json: #"{"detail": [{"msg": "bad"}]}"#),
                .badRequest(status: 422, detail: #"{"detail": [{"msg": "bad"}]}"#)
            ),
            (.init(status: 404, json: "Not Found"), .misconfigured(status: 404, detail: "Not Found")),
            (
                .init(status: 400, json: #"{"detail": "Unknown model jev-9"}"#),
                .misconfigured(status: 400, detail: #"{"detail": "Unknown model jev-9"}"#)
            ),
        ]
        for (response, expected) in cases {
            let key = StubProtocol.register { _, _ in response }
            await #expect(throws: expected) { try await client(.typeSafe, key: key).decide(state) }
        }
    }

    @Test func noNetworkIsOffline() async throws {
        let key = StubProtocol.register { _, _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: ClassificationError.offline) { try await client(.typeSafe, key: key).decide(state) }
    }

    @Test(arguments: [
        URLError.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut, .networkConnectionLost,
    ])
    func hostErrorsAreConnectionFailures(code: URLError.Code) async throws {
        let key = StubProtocol.register { _, _ in throw URLError(code) }
        await #expect(throws: ClassificationError.connectionFailed(code: code.rawValue)) {
            try await client(.typeSafe, key: key).decide(state)
        }
    }

    /// 只使用 HTTPS（PRD-03 §8）。
    @Test func plainHTTPIsRefused() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.jev("other") }
        await #expect(throws: ClassificationError.connectionFailed(code: -1)) {
            try await client(.typeSafe, key: key, baseURL: URL(string: "http://example.com")!).decide(state)
        }
        #expect(StubProtocol.requests(for: key).isEmpty)
    }

    // MARK: - 模型列表（JV-01）

    @Test func listsModelsOfBothServices() async throws {
        let jev = StubProtocol.register { _, _ in
            StubProtocol.Response(
                json:
                    #"{"models": [{"name": "jev-latest", "description": "", "release_date": ""}, {"name": "jev-1.13.0", "description": "", "release_date": ""}]}"#
            )
        }
        let openAI = StubProtocol.register { _, _ in
            StubProtocol.Response(json: #"{"object": "list", "data": [{"id": "gpt-6-luna"}, {"id": "gpt-6"}]}"#)
        }

        #expect(try await client(.typeSafe, key: jev).models() == ["jev-1.13.0", "jev-latest"])
        #expect(try await client(.openAI, key: openAI).models() == ["gpt-6", "gpt-6-luna"])
        #expect(
            StubProtocol.requests(for: jev).first?.request.url?.absoluteString == "https://api.typesafe.ai/v1/models")
        #expect(StubProtocol.requests(for: jev).first?.request.httpMethod == "GET")
    }
}
