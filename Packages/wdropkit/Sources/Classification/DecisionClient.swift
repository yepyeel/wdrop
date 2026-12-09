import Foundation

/// 分类请求失败的原因（PRD-03 §5.5）。界面文字由 App 层翻译。
public enum ClassificationError: Error, Equatable, Sendable {
    /// 网络不可用：暂停队列，网络恢复后继续。
    case offline
    /// 401 / 403：API Key 无效，暂停队列，不再重试。
    case invalidKey
    /// 429：请求过于频繁。`retryAfter` 来自响应头，单位秒。
    case rateLimited(retryAfter: TimeInterval?)
    /// 5xx：服务器错误，退避后重试。
    case server(status: Int)
    /// 超出上下文长度：缩短正文摘录后重试一次。
    case contextTooLong
    /// 404，或错误说明提到模型：服务地址或模型名称不对。队列停下，不把条目标记为失败，改好配置后再分类。
    case misconfigured(status: Int, detail: String)
    /// 400 / 422 等：这个条目的请求有问题，这个条目不再重试。
    case badRequest(status: Int, detail: String)
    /// 服务拒绝回答这个问题（OpenAI Decisions API 的 `refusal`）。
    case refused
    /// 响应的格式不对，或者选了一个不存在的类目。
    case invalidResponse
    /// 其他连接错误（如证书错误、地址不对）。
    case connectionFailed(code: Int)
}

/// 一次判断的结果（PRD-03 §5.4）。
public struct Decision: Sendable, Equatable {
    public let choice: String
    public let confidence: Double
    /// 实际应答的模型，可能和请求中的别名不同（如 `jev-latest` → `jev-1.14.0`）。
    public let model: String?
    public let inputTokens: Int?
}

/// 分类服务的客户端（D-32）。每个条目一个 `choice` 问题；只发送 `ClassificationState` 中的内容，不上传原文件。
public struct DecisionClient: Sendable {
    static let instructions = "A macOS user saved this item. Which category best describes its content?"
    private static let questionName = "category"
    private static let timeout: TimeInterval = 30

    public let configuration: ClassifierConfiguration
    private let session: URLSession
    private let decisionURL: URL
    private let modelsURL: URL
    private let validCategoryKeys: Set<String>
    private let jevQuestions: [String: JevQuestion]
    private let openAIQuestions: [OpenAIQuestion]

    public init(configuration: ClassifierConfiguration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
        self.decisionURL = configuration.provider.decisionURL(base: configuration.baseURL)
        self.modelsURL = configuration.provider.modelsURL(base: configuration.baseURL)
        let categories = configuration.categories
        self.validCategoryKeys = Set(categories.map(\.key))
        self.jevQuestions = [
            Self.questionName: JevQuestion(
                type: "choice", instructions: Self.instructions,
                criteria: Dictionary(
                    categories.map { ($0.key, $0.description) }, uniquingKeysWith: { first, _ in first }))
        ]
        self.openAIQuestions = [
            OpenAIQuestion(
                type: "choice", name: Self.questionName, instructions: Self.instructions,
                choices: categories.map { .init(value: $0.key, description: $0.description) })
        ]
    }

    /// 同样的服务，换一组选项。AI 类目候选试算时用（JV-13）。
    func with(categories: [CategoryDefinition]) -> DecisionClient {
        var configuration = configuration
        configuration.categories = categories
        return DecisionClient(configuration: configuration, session: session)
    }

    /// 判断条目属于哪个类目。
    public func decide(_ state: ClassificationState) async throws -> Decision {
        var request = URLRequest(url: decisionURL)
        request.httpMethod = "POST"
        request.httpBody = try body(for: state)
        let data = try await send(request)
        return try decision(from: data)
    }

    /// JV-03：用一个最小的请求测试连接。
    public func testConnection() async throws -> Decision {
        try await decide(
            ClassificationState(name: "wdrop connection test.txt", kind: "text", textExcerpt: "Connection test"))
    }

    /// JV-01：服务提供的模型。TypeSafe 列出别名；OpenAI 列出账号能用的全部模型。
    public func models() async throws -> [String] {
        let data = try await send(URLRequest(url: modelsURL))
        guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else {
            throw ClassificationError.invalidResponse
        }
        return (list.models?.map(\.name) ?? list.data?.map(\.id) ?? []).sorted()
    }

    // MARK: - 请求

    private func body(for state: ClassificationState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch configuration.provider {
        case .typeSafe:
            return try encoder.encode(
                JevRequest(model: configuration.model, state: state, questions: jevQuestions))
        case .openAI:
            // OpenAI 的 `input` 是一段文字：把同样的内容写成 JSON 字符串
            let input = String(decoding: try encoder.encode(state), as: UTF8.self)
            return try encoder.encode(
                OpenAIRequest(model: configuration.model, input: input, questions: openAIQuestions))
        }
    }

    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.timeoutInterval = Self.timeout
        // D-13：只使用 HTTPS
        guard request.url?.scheme == "https" else { throw ClassificationError.connectionFailed(code: -1) }
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw Self.error(for: error)
        }
        guard let http = response as? HTTPURLResponse else { throw ClassificationError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.error(
                status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return data
    }

    // MARK: - 响应

    private func decision(from data: Data) throws -> Decision {
        let decoder = JSONDecoder()
        let answer: Answer
        let model: String?
        let usage: Usage?
        switch configuration.provider {
        case .typeSafe:
            guard let response = try? decoder.decode(JevResponse.self, from: data),
                let found = response.answers[Self.questionName]
            else { throw ClassificationError.invalidResponse }
            (answer, model, usage) = (found, response.model, response.usage)
        case .openAI:
            guard let response = try? decoder.decode(OpenAIResponse.self, from: data),
                let found = response.answers.first(where: { $0.name == Self.questionName }) ?? response.answers.first
            else { throw ClassificationError.invalidResponse }
            (answer, model, usage) = (found, response.model, response.usage)
        }
        if answer.type == "refusal" { throw ClassificationError.refused }
        guard answer.type == "choice", let choice = answer.choice, validCategoryKeys.contains(choice)
        else { throw ClassificationError.invalidResponse }
        return Decision(
            choice: choice, confidence: answer.confidence ?? 0, model: model, inputTokens: usage?.inputTokens)
    }

    static func error(for error: URLError) -> ClassificationError {
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            .offline
        default:
            .connectionFailed(code: error.code.rawValue)
        }
    }

    static func error(status: Int, body: Data, retryAfter: String?) -> ClassificationError {
        let detail = String(decoding: body.prefix(2_000), as: UTF8.self)
        switch status {
        case 401, 403:
            return .invalidKey
        case 429:
            return .rateLimited(retryAfter: retryAfter.flatMap(TimeInterval.init))
        case 500...:
            return .server(status: status)
        default:
            let lowercased = detail.lowercased()
            if ["context", "too long", "too many tokens", "maximum length"].contains(where: lowercased.contains) {
                return .contextTooLong
            }
            if status == 404 || lowercased.contains("model") {
                return .misconfigured(status: status, detail: detail)
            }
            return .badRequest(status: status, detail: detail)
        }
    }
}

// MARK: - 接口格式

private struct JevRequest: Encodable {
    let model: String
    let state: ClassificationState
    let questions: [String: JevQuestion]
}

private struct JevQuestion: Encodable, Sendable {
    let type: String
    let instructions: String
    let criteria: [String: String]
}

private struct OpenAIRequest: Encodable {
    let model: String
    let input: String
    let questions: [OpenAIQuestion]
}

private struct OpenAIQuestion: Encodable, Sendable {
    struct Choice: Encodable, Sendable {
        let value: String
        let description: String
    }

    let type: String
    let name: String
    let instructions: String
    let choices: [Choice]
}

private struct Answer: Decodable {
    let type: String
    let name: String?
    let choice: String?
    let confidence: Double?
}

private struct Usage: Decodable {
    let inputTokens: Int?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
    }
}

private struct JevResponse: Decodable {
    let model: String?
    let answers: [String: Answer]
    let usage: Usage?
}

private struct OpenAIResponse: Decodable {
    let model: String?
    let answers: [Answer]
    let usage: Usage?
}

/// TypeSafe：`{"models": [{"name": …}]}`；OpenAI：`{"data": [{"id": …}]}`。
private struct ModelList: Decodable {
    struct Named: Decodable { let name: String }
    struct Identified: Decodable { let id: String }

    let models: [Named]?
    let data: [Identified]?
}
