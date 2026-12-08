import Core
import Foundation
import Testing

@testable import Extraction

/// D-37：使用真实 URLSession 和重定向代理，由 URLProtocol 提供响应，所有请求都在内存中完成。
struct LinkLoaderTests {
    @Test(arguments: [LinkLoader.Kind.page, .image])
    func rejectsCrossSiteRedirectBeforeSendingRequest(_ kind: LinkLoader.Kind) async throws {
        let fixture = LinkHTTPFixture()
        defer { fixture.close() }
        let source = fixture.url(host: "source.invalid", path: "start")
        let outside = fixture.url(host: "outside.invalid", path: "private")
        fixture.reply(to: source, redirectingTo: outside)
        fixture.reply(to: outside, html: "<title>不应访问</title>")

        do {
            _ = try await fixture.loader.load(source, kind, access: .init(site: source))
            Issue.record("不能跟随跨站跳转")
        } catch LinkLoader.Failure.badStatus(302) {
            // 拒绝跳转后，URLSession 返回原始 302 响应。
        }

        #expect(fixture.visited == [source])
    }

    @Test func allowsSameSiteHTTPToHTTPSRedirect() async throws {
        let fixture = LinkHTTPFixture()
        defer { fixture.close() }
        let source = fixture.url(host: "source.invalid", path: "start", scheme: "http")
        let destination = fixture.url(host: "source.invalid", path: "finish")
        fixture.reply(to: source, redirectingTo: destination)
        fixture.reply(to: destination, html: "<head><title>同站跳转</title></head>")

        let response = try await fixture.loader.load(source, .page, access: .init(site: source))

        #expect(response.url == destination)
        #expect(LinkMetadata.parse(response.data, url: response.url).title == "同站跳转")
        #expect(fixture.visited == [source, destination])
    }

    /// D-36：原请求开始后用户标记敏感，即使跳转仍在同一主机也不能再发请求。
    @Test func rechecksSensitivityBeforeRedirect() async throws {
        let fixture = LinkHTTPFixture()
        defer { fixture.close() }
        let source = fixture.url(host: "source.invalid", path: "start")
        let destination = fixture.url(host: "source.invalid", path: "finish")
        let database = try AppDatabase.inMemory()
        let item = try database.insert(
            Item(
                zone: .clipboard, kind: .link, title: source.absoluteString,
                searchText: source.absoluteString))
        fixture.reply(to: source, redirectingTo: destination) {
            try database.setSensitive(true, for: [item.id])
        }
        fixture.reply(to: destination, html: "<title>不应访问</title>")
        let access = LinkRequestAccess(site: source) {
            guard try database.linkNeedingMetadata(id: item.id, since: .distantPast) != nil else {
                throw LinkRequestAccess.Failure.noLongerEligible
            }
        }

        do {
            _ = try await fixture.loader.load(source, .page, access: access)
            Issue.record("标记敏感后不能继续跳转")
        } catch LinkLoader.Failure.badStatus(302) {
        }

        #expect(fixture.visited == [source])
    }
}

/// 每个用例使用独立的 URL 路径和会话，注册表和访问记录加锁，支持测试并行运行。
private final class LinkHTTPFixture: @unchecked Sendable {
    struct Reply: Sendable {
        var destination: URL?
        var html = ""
        var beforeResponse: @Sendable () throws -> Void = {}
    }

    private let id = UUID().uuidString
    private let lock = NSLock()
    private var replies: [URL: Reply] = [:]
    private var requests: [URL] = []
    let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkHTTPProtocol.self]
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
        LinkHTTPProtocol.register(self, id: id)
    }

    var loader: LinkLoader { .using(session) }
    var visited: [URL] { lock.withLock { requests } }

    func url(host: String, path: String, scheme: String = "https") -> URL {
        URL(string: "\(scheme)://\(host)/\(id)/\(path)")!
    }

    func reply(to url: URL, html: String) {
        lock.withLock { replies[url] = Reply(html: html) }
    }

    func reply(to url: URL, redirectingTo destination: URL, beforeResponse: @escaping @Sendable () throws -> Void = {})
    {
        lock.withLock { replies[url] = Reply(destination: destination, beforeResponse: beforeResponse) }
    }

    func response(to url: URL) throws -> Reply {
        try lock.withLock {
            requests.append(url)
            guard let reply = replies[url] else { throw URLError(.badServerResponse) }
            return reply
        }
    }

    func close() {
        session.invalidateAndCancel()
        LinkHTTPProtocol.unregister(id: id)
    }
}

private final class LinkHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: LinkHTTPFixture] = [:]

    static func register(_ fixture: LinkHTTPFixture, id: String) {
        lock.withLock { fixtures[id] = fixture }
    }

    static func unregister(id: String) {
        _ = lock.withLock { fixtures.removeValue(forKey: id) }
    }

    private let stopLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        stopLock.withLock { isStopped = true }
    }

    override func startLoading() {
        do {
            guard let url = request.url, url.pathComponents.count > 1,
                let fixture = Self.lock.withLock({ Self.fixtures[url.pathComponents[1]] })
            else { throw URLError(.badURL) }
            let reply = try fixture.response(to: url)
            try reply.beforeResponse()
            let response = HTTPURLResponse(
                url: url, statusCode: reply.destination == nil ? 200 : 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html", "Location": reply.destination?.absoluteString ?? ""])!
            if let destination = reply.destination {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: destination), redirectResponse: response)
                // 等待重定向代理决定放行还是拒绝：放行时 CFNetwork 会先调用 stopLoading()，
                // 拒绝时则继续把原始 302 响应交回给调用方。
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                    guard !stopLock.withLock({ isStopped }) else { return }
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data(reply.html.utf8))
                    client?.urlProtocolDidFinishLoading(self)
                }
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.html.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
