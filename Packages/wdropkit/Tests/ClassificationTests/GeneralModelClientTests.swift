import Foundation
import Testing

@testable import Classification

/// JV-13、D-85：两种通用模型服务的请求和响应。不联网，只用模拟的响应。
struct GeneralModelClientTests {
    private let schema = #"{"type": "object", "additionalProperties": false, "properties": {}}"#

    private func client(
        _ provider: GeneralModelProvider = .anthropic, key: String, model: String? = nil, baseURL: URL? = nil
    ) -> GeneralModelClient {
        GeneralModelClient(
            configuration: .init(provider: provider, apiKey: key, model: model, baseURL: baseURL),
            session: StubProtocol.session)
    }

    @Test func anthropicRequestMatchesTheMessagesAPI() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.anthropic(#"{"candidates": []}"#) }

        let text = try await client(key: key).generateJSON(system: "rules", prompt: "items", schema: schema)

        #expect(text == #"{"candidates": []}"#)
        let recorded = try #require(StubProtocol.requests(for: key).first)
        #expect(recorded.request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(recorded.request.value(forHTTPHeaderField: "x-api-key") == key)
        #expect(recorded.request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(recorded.request.value(forHTTPHeaderField: "Authorization") == nil)
        let json = recorded.json
        #expect(json["model"] as? String == "claude-opus-5-5")
        #expect(json["system"] as? String == "rules")
        #expect(json["max_tokens"] as? Int == 16_000)
        let messages = try #require(json["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "items"]])
        let output = try #require(json["output_config"] as? [String: Any])
        let format = try #require(output["format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        #expect((format["schema"] as? [String: Any])?["type"] as? String == "object")
    }

    /// 新模型默认带上拒答回退和 effort。
    @Test func currentClaudeModelsUseRefusalFallback() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.anthropic("{}") }
        _ = try await client(key: key).generateJSON(system: "", prompt: "", schema: schema)
        let recorded = try #require(StubProtocol.requests(for: key).first)
        #expect(recorded.json["fallbacks"] as? String == "default")
        #expect(recorded.request.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        #expect((recorded.json["output_config"] as? [String: Any])?["effort"] as? String == "medium")
    }

    /// 旧模型和兼容网关不认识这两项，发送了整个请求都会被拒绝。
    @Test(arguments: [
        ("claude-haiku-5-5", nil as String?),
        ("claude-opus-5-5", "https://gateway.example.com/v1"),
    ])
    func otherModelsAndGatewaysSkipThoseOptions(model: String, address: String?) async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.anthropic("{}") }
        _ = try await client(key: key, model: model, baseURL: address.flatMap(URL.init(string:)))
            .generateJSON(system: "", prompt: "", schema: schema)
        let recorded = try #require(StubProtocol.requests(for: key).first)
        #expect(recorded.json["fallbacks"] == nil)
        #expect(recorded.request.value(forHTTPHeaderField: "anthropic-beta") == nil)
        #expect((recorded.json["output_config"] as? [String: Any])?["effort"] == nil)
    }

    @Test func anthropicRefusalIsReported() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(json: #"{"content": [], "stop_reason": "refusal"}"#)
        }
        await #expect(throws: ClassificationError.refused) {
            try await client(key: key).generateJSON(system: "", prompt: "", schema: schema)
        }
    }

    /// 思考块不算回答。
    @Test func onlyTextBlocksAreRead() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(
                json:
                    #"{"content": [{"type": "thinking", "thinking": ""}, {"type": "text", "text": "{}"}], "stop_reason": "end_turn"}"#
            )
        }
        #expect(try await client(key: key).generateJSON(system: "", prompt: "", schema: schema) == "{}")
    }

    @Test func emptyAnswerIsInvalid() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(json: #"{"content": [], "stop_reason": "max_tokens"}"#)
        }
        await #expect(throws: ClassificationError.invalidResponse) {
            try await client(key: key).generateJSON(system: "", prompt: "", schema: schema)
        }
    }

    @Test func openAIRequestMatchesChatCompletions() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.chat(#"{"candidates": []}"#) }

        let text = try await client(.openAI, key: key, model: "some-model")
            .generateJSON(system: "rules", prompt: "items", schema: schema)

        #expect(text == #"{"candidates": []}"#)
        let recorded = try #require(StubProtocol.requests(for: key).first)
        #expect(recorded.request.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(recorded.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
        #expect(recorded.request.value(forHTTPHeaderField: "x-api-key") == nil)
        let json = recorded.json
        #expect(json["model"] as? String == "some-model")
        #expect((json["response_format"] as? [String: String])?["type"] == "json_object")
        let messages = try #require(json["messages"] as? [[String: String]])
        #expect(messages[0]["role"] == "system")
        // 兼容的服务要求提示中出现 JSON，格式也靠提示说明
        #expect(messages[0]["content"]?.contains("JSON Schema") == true)
        #expect(messages[1] == ["role": "user", "content": "items"])
    }

    @Test func compatibleServicesUseTheirOwnAddress() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.chat("{}") }
        _ = try await client(
            .openAI, key: key, model: "m", baseURL: URL(string: "https://api.example.com/compatible/v1")
        )
        .generateJSON(system: "", prompt: "", schema: schema)
        #expect(
            StubProtocol.requests(for: key).first?.request.url?.absoluteString
                == "https://api.example.com/compatible/v1/chat/completions")
    }

    @Test func openAIRefusalIsReported() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(
                json: #"{"choices": [{"message": {"content": null, "refusal": "no"}}]}"#)
        }
        await #expect(throws: ClassificationError.refused) {
            try await client(.openAI, key: key, model: "m").generateJSON(system: "", prompt: "", schema: schema)
        }
    }

    /// 错误原因和分类服务一致，设置页显示同样的文字。
    @Test(arguments: [
        (401, ClassificationError.invalidKey),
        (429, ClassificationError.rateLimited(retryAfter: nil)),
        (529, ClassificationError.server(status: 529)),
    ])
    func httpErrorsAreClassified(status: Int, expected: ClassificationError) async throws {
        let key = StubProtocol.register { _, _ in StubProtocol.Response(status: status, json: "{}") }
        await #expect(throws: expected) {
            try await client(key: key).generateJSON(system: "", prompt: "", schema: schema)
        }
    }

    /// D-13：只使用 HTTPS，API Key 不走明文。
    @Test func plainHTTPIsRefused() async throws {
        let key = StubProtocol.register { _, _ in StubAnswer.anthropic("{}") }
        await #expect(throws: ClassificationError.connectionFailed(code: -1)) {
            try await client(key: key, baseURL: URL(string: "http://api.example.com/v1"))
                .generateJSON(system: "", prompt: "", schema: schema)
        }
        #expect(StubProtocol.requests(for: key).isEmpty)
    }

    @Test func connectionTestDoesNotSendItemContent() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(json: #"{"model": "claude-opus-5-5", "content": [], "stop_reason": "max_tokens"}"#)
        }
        #expect(try await client(key: key).testConnection() == "claude-opus-5-5")
        let json = try #require(StubProtocol.requests(for: key).first).json
        #expect(json["model"] as? String == "claude-opus-5-5")
        #expect((json["messages"] as? [[String: String]])?.first?["content"] == "Reply with OK.")
    }

    @Test func modelsAreListedAndSorted() async throws {
        let key = StubProtocol.register { _, _ in
            StubProtocol.Response(json: #"{"data": [{"id": "b-model"}, {"id": "a-model"}]}"#)
        }
        #expect(try await client(key: key).models() == ["a-model", "b-model"])
        #expect(
            StubProtocol.requests(for: key).first?.request.url?.absoluteString
                == "https://api.anthropic.com/v1/models?limit=1000")
    }

    /// OpenAI 兼容的服务没有默认模型，没选模型时不发请求（D-85）。
    @Test func openAINeedsAModelToBeChosen() throws {
        let name = "text-model-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = APIKeyStore(service: "test.\(name)")
        try store.save("key", forGeneralModel: .openAI)
        defer { try? store.delete(forGeneralModel: .openAI) }
        let preferences = GeneralModelPreferences(defaults: defaults)
        #expect(preferences.configuration(provider: .openAI, keyStore: store) == nil)
        preferences.save(.init(model: "m", baseURL: ""), for: .openAI)
        #expect(preferences.configuration(provider: .openAI, keyStore: store)?.model == "m")
    }

    /// 兼容服务的 Key 不能覆盖分类服务的 OpenAI Key（D-85）。
    @Test func generalModelKeysAreSeparateFromDecisionKeys() throws {
        let store = APIKeyStore(service: "test.text-model-\(UUID())")
        try store.save("decision", for: .openAI)
        try store.save("text", forGeneralModel: .openAI)
        defer {
            try? store.delete(for: .openAI)
            try? store.delete(forGeneralModel: .openAI)
        }
        #expect(store.key(for: .openAI) == "decision")
        #expect(store.key(forGeneralModel: .openAI) == "text")
    }
}
