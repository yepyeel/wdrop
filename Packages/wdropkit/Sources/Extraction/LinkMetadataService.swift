import Core
import Foundation
import os

/// 获取链接的网页标题和网站图标（CB-09、D-37，设置项，默认关）：访问链接，只读取网页开头的 `<head>`，
/// 标题写回条目，图标按域名缓存。只有用户打开这个设置后才联网（D-13）。
///
/// 等待获取的链接由数据库查询得出，App 重启后继续。网页打不开、不是网页时只记下获取过；断网时不记下，过一会儿再试。
public struct LinkMetadataService: Sendable {
    private static let batchSize = 10
    /// 断网后多久再试。
    static let retryDelay: Duration = .seconds(5 * 60)
    /// 网站图标多久更新一次；网站没有可用的图标时，过多久再试。
    static let iconLifetime: TimeInterval = 30 * 86_400
    static let missingIconLifetime: TimeInterval = 7 * 86_400

    public let database: AppDatabase
    /// 打开设置的时间：只获取之后放进来的链接。
    public let since: Date
    /// 被忽略 App 中的条目不访问（PRD-03 §8）。
    public let ignoredApps: Set<String>
    let loader: LinkLoader

    public init(database: AppDatabase, since: Date, ignoredApps: Set<String>) {
        self.init(database: database, since: since, ignoredApps: ignoredApps, loader: .live)
    }

    init(database: AppDatabase, since: Date, ignoredApps: Set<String>, loader: LinkLoader) {
        self.database = database
        self.since = since
        self.ignoredApps = ignoredApps
        self.loader = loader
    }

    /// 一直运行到任务取消：每当有新的链接等待获取，就在后台处理完。
    public func run() async {
        do {
            for try await backlog in database.observeLinkMetadataBacklog(since: since, ignoredApps: ignoredApps)
            where backlog > 0 {
                while await processBacklog() == .offline {
                    try await Task.sleep(for: Self.retryDelay)
                }
            }
        } catch {
            // 取消或数据库观察失败时停止，下次启动再补
        }
    }

    enum Outcome {
        case finished, offline
    }

    /// 处理完所有等待获取的链接，一次访问一个。
    @concurrent
    func processBacklog() async -> Outcome {
        while !Task.isCancelled {
            guard
                let batch = try? database.linksNeedingMetadata(
                    since: since, ignoredApps: ignoredApps, limit: Self.batchSize),
                !batch.isEmpty
            else { return .finished }
            for item in batch {
                guard !Task.isCancelled else { return .finished }
                do {
                    let title = try await fetch(item)
                    try database.saveLinkTitle(title, for: item.id)
                } catch LinkRequestAccess.Failure.noLongerEligible {
                    // CB-09、D-36：批次查询后被标为敏感、删除或改为忽略来源的条目跳过。
                    continue
                } catch let error as URLError where Self.isOffline(error) {
                    return .offline
                } catch {
                    // 取消或数据库失败时停下，避免一直重试同一批。
                    return .finished
                }
            }
        }
        return .finished
    }

    /// 网页的标题；顺便获取网站图标。不是网页（如 PDF 的链接）或打不开时没有标题，图标用网站根目录的 /favicon.ico。
    /// 断网、取消或条目不再允许访问时停止本次获取。
    func fetch(_ item: Item) async throws -> String? {
        guard let url = URL(string: item.searchText), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
            let host = url.host()?.lowercased()
        else { return nil }
        let access = LinkRequestAccess(site: url) {
            guard
                let current = try database.linkNeedingMetadata(id: item.id, since: since, ignoredApps: ignoredApps),
                current.searchText == item.searchText
            else { throw LinkRequestAccess.Failure.noLongerEligible }
        }
        let page: LinkLoader.Response?
        do {
            page = try await loader.load(url, .page, access: access)
        } catch let error as URLError where Self.isOffline(error) {
            throw error
        } catch {
            page = nil
        }
        // 请求期间标记敏感、删除或关闭开关时，不再请求图标或保存此次获取的结果。
        try access.check(url)
        let metadata = LinkMetadata.parse(page?.data ?? Data(), url: page?.url ?? url, charset: page?.charset)
        if needsIcon(for: host) {
            try await fetchIcon(for: host, from: metadata.iconURLs, access: access)
        }
        return metadata.title
    }

    private func needsIcon(for host: String) -> Bool {
        guard let freshness = try? database.siteIconFreshness(for: host) else { return true }
        let lifetime = freshness.hasIcon ? Self.iconLifetime : Self.missingIconLifetime
        return freshness.fetchedAt < Date.now.addingTimeInterval(-lifetime)
    }

    /// 按顺序试候选地址，每次访问前重查权限，第一个能解码的图片缩小后保存；都不行时记下没有可用的图标。
    private func fetchIcon(for host: String, from candidates: [URL], access: LinkRequestAccess) async throws {
        for url in candidates {
            let response: LinkLoader.Response?
            do {
                response = try await loader.load(url, .image, access: access)
            } catch let error as URLError where Self.isOffline(error) {
                throw error
            } catch {
                response = nil
            }
            try access.check(url)
            if let response, let png = SiteIcon.png(from: response.data) {
                try? database.saveSiteIcon(png, for: host)
                return
            }
        }
        try? database.saveSiteIcon(Data(), for: host)
    }

    /// 断网、找不到服务器等暂时的问题：过一会儿再试。
    static func isOffline(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff]
            .contains(error.code)
    }
}

/// CB-09、D-36、D-37：网页、每个图标和每一次 HTTP 跳转共用的检查。
struct LinkRequestAccess: Sendable {
    enum Failure: Error {
        case noLongerEligible, outsideSite
    }

    let site: URL
    var validate: @Sendable () throws -> Void = {}

    func check(_ url: URL) throws {
        try Task.checkCancellation()
        guard LinkMetadata.isSameSite(url, as: site) else { throw Failure.outsideSite }
        try validate()
    }
}

/// 块级流式下载代理：按 URLSession 数据块接收网页/图标，替代逐字节 async 挂起（262,144 次 → ~10 次）。
/// 保留相同的跨站重定向拦截、状态码与 MIME 校验、256 KB 与 `</head>` 提前截断语义。
private final class LinkDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let headEndBytes: [UInt8] = Array("</head>".utf8)

    private struct State {
        var continuation: CheckedContinuation<LinkLoader.Response, any Error>?
        var data = Data()
        var finalURL: URL
        var charset: String?
        var task: URLSessionDataTask?
        var cancelled = false
    }

    private let kind: LinkLoader.Kind
    private let access: LinkRequestAccess
    private let state: OSAllocatedUnfairLock<State>

    init(initialURL: URL, kind: LinkLoader.Kind, access: LinkRequestAccess) {
        self.kind = kind
        self.access = access
        self.state = OSAllocatedUnfairLock(initialState: State(finalURL: initialURL))
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<LinkLoader.Response, any Error>
    ) {
        let alreadyCancelled: Bool = state.withLock { state in
            state.task = task
            if state.cancelled {
                return true
            }
            state.continuation = continuation
            return false
        }
        if alreadyCancelled {
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        task.delegate = self
        task.resume()
    }

    func cancel() {
        let (task, continuation): (URLSessionDataTask?, CheckedContinuation<LinkLoader.Response, any Error>?) =
            state.withLock { state in
                state.cancelled = true
                let c = state.continuation
                state.continuation = nil
                return (state.task, c)
            }
        task?.cancel()
        continuation?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<LinkLoader.Response, any Error>) {
        let continuation: CheckedContinuation<LinkLoader.Response, any Error>? = state.withLock { state in
            let c = state.continuation
            state.continuation = nil
            return c
        }
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        do {
            guard let url = request.url else { return completionHandler(nil) }
            try access.check(url)
            completionHandler(request)
        } catch {
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(LinkLoader.Failure.unsupportedType))
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            finish(.failure(LinkLoader.Failure.badStatus(http.statusCode)))
            completionHandler(.cancel)
            return
        }
        let mimeType = http.mimeType?.lowercased() ?? ""
        let accepts =
            switch kind {
            case .page: mimeType == "text/html" || mimeType == "application/xhtml+xml"
            // 有的网站给 .ico 的类型不标准，交给解码时判断
            case .image: mimeType.hasPrefix("image/") || mimeType == "application/octet-stream" || mimeType.isEmpty
            }
        guard accepts else {
            finish(.failure(LinkLoader.Failure.unsupportedType))
            completionHandler(.cancel)
            return
        }
        state.withLock { state in
            if let url = http.url { state.finalURL = url }
            state.charset = http.textEncodingName
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let earlyResponse: LinkLoader.Response? = state.withLock { state in
            guard state.continuation != nil else { return nil }
            let remaining = LinkLoader.maximumSize - state.data.count
            guard remaining > 0 else {
                return LinkLoader.Response(data: state.data, url: state.finalURL, charset: state.charset)
            }
            let previousCount = state.data.count
            if chunk.count <= remaining {
                state.data.append(chunk)
            } else {
                state.data.append(chunk.prefix(remaining))
            }
            if kind == .page,
                let headEnd = Self.findHeadEnd(in: state.data, startingAt: max(0, previousCount - 6))
            {
                if headEnd < state.data.count {
                    state.data.removeSubrange(headEnd...)
                }
                return LinkLoader.Response(data: state.data, url: state.finalURL, charset: state.charset)
            }
            if state.data.count >= LinkLoader.maximumSize {
                return LinkLoader.Response(data: state.data, url: state.finalURL, charset: state.charset)
            }
            return nil
        }
        if let earlyResponse {
            dataTask.cancel()
            finish(.success(earlyResponse))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            finish(.failure(error))
            return
        }
        let response: LinkLoader.Response = state.withLock { state in
            LinkLoader.Response(data: state.data, url: state.finalURL, charset: state.charset)
        }
        finish(.success(response))
    }

    /// 零分配查找不区分大小写的 `</head>`，返回其结束后的偏移位置。
    private static func findHeadEnd(in data: Data, startingAt start: Int) -> Int? {
        let needle = headEndBytes
        let needleLen = needle.count
        guard data.count >= needleLen else { return nil }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let limit = data.count - needleLen
            guard start <= limit else { return nil }
            var i = start
            while i <= limit {
                if base[i] == 0x3C && base[i + 1] == 0x2F {  // "</"
                    var matched = true
                    for offset in 2..<needleLen {
                        var b = base[i + offset]
                        if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                        if b != needle[offset] {
                            matched = false
                            break
                        }
                    }
                    if matched { return i + needleLen }
                }
                i += 1
            }
            return nil
        }
    }
}

/// 访问网址，只读取开头的一部分（CB-09）。测试中换成不联网的版本。
struct LinkLoader: Sendable {
    enum Kind: Sendable {
        /// 网页：只接受 HTML，读到 `</head>` 或 256 KB 为止。
        case page
        /// 网站图标：只接受图片，最多 256 KB。
        case image
    }

    struct Response: Sendable {
        var data: Data
        /// 跳转后的最终地址。
        var url: URL
        var charset: String?
    }

    enum Failure: Error {
        case badStatus(Int)
        /// 不是网页或图片，没有读取内容。
        case unsupportedType
    }

    static let maximumSize = 256 * 1_024

    let request: @Sendable (URL, Kind, LinkRequestAccess) async throws -> Response

    func load(_ url: URL, _ kind: Kind, access: LinkRequestAccess) async throws -> Response {
        try access.check(url)
        let response = try await request(url, kind, access)
        try access.check(response.url)
        return response
    }

    /// 不保存 Cookie 和缓存，也不带上用户在浏览器中的登录状态。
    static let live = using(session)

    /// 测试中注入 URLProtocol，验证真实的 URLSession 跳转流程，不访问网络。
    static func using(_ session: URLSession) -> LinkLoader {
        LinkLoader { url, kind, access in
            var request = URLRequest(url: url)
            request.setValue(
                kind == .page ? "text/html,application/xhtml+xml" : "image/*", forHTTPHeaderField: "Accept")
            let delegate = LinkDownloadDelegate(initialURL: url, kind: kind, access: access)
            let task = session.dataTask(with: request)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.start(task: task, continuation: continuation)
                }
            } onCancel: {
                delegate.cancel()
            }
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}
