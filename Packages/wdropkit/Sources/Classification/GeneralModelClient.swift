import Foundation

/// 通用模型的客户端（JV-13、D-85）。Swift 没有官方 SDK，也不加第三方依赖（D-18），直接用 URLSession。
/// 错误沿用 `ClassificationError`，设置页显示同样的原因。
public struct GeneralModelClient: Sendable {
    /// 生成候选要等模型想完，比分类请求慢得多。
    private static let timeout: TimeInterval = 120
    private static let anthropicVersion = "2026-10-21"
    private static let refusalFallbackBeta = "server-side-fallback-2026-07-01"
    /// 这些模型支持服务端的拒答回退和 `effort`。其他模型不发送这两项，否则请求会被拒绝。
    private static let currentClaudeModels: Set<String> = [
        "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5",
    ]

    public let configuration: GeneralModelConfiguration
    private let session: URLSession

    public init(configuration: GeneralModelConfiguration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    /// 让模型按 `schema`（JSON Schema）回答，返回它写的 JSON 文字。
    public func generateJSON(system: String, prompt: String, schema: String) async throws -> String {
        switch configuration.provider {
        case .anthropic: try await anthropicJSON(system: system, prompt: prompt, schema: schema)
        case .openAI: try await openAIJSON(system: system, prompt: prompt, schema: schema)
        }
    }

    /// 用一个最小的请求测试连接，返回实际应答的模型。不发送条目内容。
    public func testConnection() async throws -> String? {
        let question = "Reply with OK."
        let body: [String: Any]
        switch configuration.provider {
        case .anthropic:
            body = [
                "model": configuration.model, "max_tokens": 64,
                "messages": [["role": "user", "content": question]],
            ]
        case .openAI:
            body = ["model": configuration.model, "messages": [["role": "user", "content": question]]]
        }
        let data = try await post(path: messagesPath, body: body)
        return (try? JSONDecoder().decode(ModelName.self, from: data))?.model
    }

    /// 服务提供的模型。
    public func models() async throws -> [String] {
        var url = configuration.baseURL.appending(path: "models")
        if configuration.provider == .anthropic {
            url.append(queryItems: [URLQueryItem(name: "limit", value: "1000")])
        }
        let data = try await send(URLRequest(url: url))
        guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else {
            throw ClassificationError.invalidResponse
        }
        return list.data.map(\.id).sorted()
    }

    // MARK: - 请求

    private var messagesPath: String {
        switch configuration.provider {
        case .anthropic: "messages"
        case .openAI: "chat/completions"
        }
    }

    /// 只有官方地址上的新模型才带这两项：兼容网关和旧模型可能不认识，会拒绝整个请求。
    private var usesCurrentClaudeFeatures: Bool {
        configuration.baseURL == GeneralModelProvider.anthropic.defaultBaseURL
            && Self.currentClaudeModels.contains(configuration.model)
    }

    private func anthropicJSON(system: String, prompt: String, schema: String) async throws -> String {
        let schemaObject = try JSONSerialization.jsonObject(with: Data(schema.utf8))
        var output: [String: Any] = ["format": ["type": "json_schema", "schema": schemaObject]]
        var body: [String: Any] = [
            "model": configuration.model, "max_tokens": 16_000, "system": system,
            "messages": [["role": "user", "content": prompt]],
        ]
        var headers: [String: String] = [:]
        if usesCurrentClaudeFeatures {
            output["effort"] = "medium"
            // 条目里常有日志和代码，安全分类器偶尔会误拒；回退后换一个模型继续，不用用户重试
            body["fallbacks"] = "default"
            headers["anthropic-beta"] = Self.refusalFallbackBeta
        }
        body["output_config"] = output
        let data = try await post(path: messagesPath, body: body, headers: headers)
        guard let response = try? JSONDecoder().decode(AnthropicResponse.self, from: data) else {
            throw ClassificationError.invalidResponse
        }
        if response.stopReason == "refusal" { throw ClassificationError.refused }
        let text = response.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        guard !text.isEmpty else { throw ClassificationError.invalidResponse }
        return text
    }

    private func openAIJSON(system: String, prompt: String, schema: String) async throws -> String {
        // 兼容的服务不一定支持 json_schema，json_object 最通用；格式写进提示，由调用方校验
        let instructions = system + "\n\nReply with one JSON object that matches this JSON Schema:\n" + schema
        let body: [String: Any] = [
            "model": configuration.model,
            "messages": [["role": "system", "content": instructions], ["role": "user", "content": prompt]],
            "response_format": ["type": "json_object"],
        ]
        let data = try await post(path: messagesPath, body: body)
        guard let response = try? JSONDecoder().decode(OpenAIChatResponse.self, from: data),
            let message = response.choices.first?.message
        else { throw ClassificationError.invalidResponse }
        if message.refusal != nil { throw ClassificationError.refused }
        guard let text = message.content, !text.isEmpty else { throw ClassificationError.invalidResponse }
        return text
    }

    private func post(path: String, body: [String: Any], headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: configuration.baseURL.appending(path: path))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.timeoutInterval = Self.timeout
        // D-13：只使用 HTTPS
        guard request.url?.scheme == "https" else { throw ClassificationError.connectionFailed(code: -1) }
        switch configuration.provider {
        case .anthropic:
            request.setValue(configuration.apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        case .openAI:
            request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw DecisionClient.error(for: error)
        }
        guard let http = response as? HTTPURLResponse else { throw ClassificationError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw DecisionClient.error(
                status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return data
    }
}

// MARK: - 接口格式

private struct ModelName: Decodable {
    let model: String?
}

private struct ModelList: Decodable {
    struct Model: Decodable { let id: String }
    let data: [Model]
}

private struct AnthropicResponse: Decodable {
    struct Block: Decodable {
        let type: String
        let text: String?
    }

    let content: [Block]
    let stopReason: String?

    enum CodingKeys: String, CodingKey {
        case content
        case stopReason = "stop_reason"
    }
}

private struct OpenAIChatResponse: Decodable {
    struct Choice: Decodable { let message: Message }
    struct Message: Decodable {
        let content: String?
        let refusal: String?
    }

    let choices: [Choice]
}
