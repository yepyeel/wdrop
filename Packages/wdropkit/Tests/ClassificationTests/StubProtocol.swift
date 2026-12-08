import Foundation

/// 模拟分类服务的响应，不联网。测试并行运行，按请求中的 API Key 找到各自的处理函数。
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body: Data
        /// 过多久才返回，模拟进行中的请求。不阻塞其他请求。
        var delay: TimeInterval = 0

        init(status: Int = 200, headers: [String: String] = [:], json: String, delay: TimeInterval = 0) {
            self.status = status
            self.headers = headers
            body = Data(json.utf8)
            self.delay = delay
        }
    }

    typealias Handler = @Sendable (URLRequest, Data) throws -> Response

    struct Recorded {
        let request: URLRequest
        let body: Data

        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var recorded: [String: [Recorded]] = [:]

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }()

    /// 用一个新的 API Key 注册处理函数，返回这个 Key。
    static func register(_ handler: @escaping Handler) -> String {
        let key = "test-\(UUID().uuidString)"
        lock.withLock { handlers[key] = handler }
        return key
    }

    static func requests(for key: String) -> [Recorded] {
        lock.withLock { recorded[key] ?? [] }
    }

    private let stateLock = NSLock()
    nonisolated(unsafe) private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        stateLock.withLock { isStopped = true }
    }

    override func startLoading() {
        let key =
            request.value(forHTTPHeaderField: "x-api-key")
            ?? request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let body = Self.body(of: request)
        let handler = Self.lock.withLock {
            Self.recorded[key, default: []].append(Recorded(request: request, body: body))
            return Self.handlers[key]
        }
        do {
            guard let handler else { throw URLError(.badServerResponse) }
            let response = try handler(request, body)
            guard response.delay > 0 else { return respond(with: response) }
            DispatchQueue.global().asyncAfter(deadline: .now() + response.delay) { [self] in
                // 请求已经被取消时不再返回
                guard !stateLock.withLock({ isStopped }) else { return }
                respond(with: response)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func respond(with response: Response) {
        let http = HTTPURLResponse(
            url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLProtocol 中的请求体在 `httpBodyStream` 里。
    private static func body(of request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// 两种服务的成功响应。
enum StubAnswer {
    static func jev(_ choice: String, confidence: Double = 0.9, model: String = "jev-1.14.0") -> StubProtocol.Response {
        StubProtocol.Response(
            json: """
                {"model": "\(model)", "answers": {"category": {"type": "choice", "choice": "\(choice)",
                "confidence": \(confidence), "probabilities": {"\(choice)": \(confidence)}}},
                "usage": {"input_tokens": 120, "output_tokens": 0}}
                """)
    }

    /// Claude Messages API 的回答。
    static func anthropic(_ text: String) -> StubProtocol.Response {
        let body: [String: Any] = [
            "model": "claude-opus-5-5", "stop_reason": "end_turn", "content": [["type": "text", "text": text]],
        ]
        return StubProtocol.Response(
            json: String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self))
    }

    /// OpenAI Chat Completions 的回答。
    static func chat(_ text: String) -> StubProtocol.Response {
        let body: [String: Any] = ["model": "m", "choices": [["message": ["content": text]]]]
        return StubProtocol.Response(
            json: String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self))
    }

    static func openAI(_ choice: String, confidence: Double = 0.9) -> StubProtocol.Response {
        StubProtocol.Response(
            json: """
                {"model": "gpt-6-luna-2026-10-01", "answers": [{"type": "choice", "name": "category",
                "choice": "\(choice)", "probabilities": [{"value": "\(choice)", "probability": \(confidence)}],
                "confidence": \(confidence)}], "usage": {"input_tokens": 150, "output_tokens": 0}}
                """)
    }
}
