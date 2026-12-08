import Core
import Foundation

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
        guard let icon = try? database.siteIcon(for: host) else { return true }
        let lifetime = icon.data.isEmpty ? Self.missingIconLifetime : Self.iconLifetime
        return icon.fetchedAt < Date.now.addingTimeInterval(-lifetime)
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

/// URLSession 默认会自动跳转；在新请求发送之前检查，不能等拿到最终地址后才拒绝。
private final class LinkRedirectDelegate: NSObject, URLSessionTaskDelegate {
    let access: LinkRequestAccess

    init(access: LinkRequestAccess) {
        self.access = access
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
            let (bytes, response) = try await session.bytes(
                for: request, delegate: LinkRedirectDelegate(access: access))
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw Failure.unsupportedType }
            guard (200..<300).contains(http.statusCode) else { throw Failure.badStatus(http.statusCode) }
            let mimeType = http.mimeType?.lowercased() ?? ""
            let accepts =
                switch kind {
                case .page: mimeType == "text/html" || mimeType == "application/xhtml+xml"
                // 有的网站给 .ico 的类型不标准，交给解码时判断
                case .image: mimeType.hasPrefix("image/") || mimeType == "application/octet-stream" || mimeType.isEmpty
                }
            guard accepts else { throw Failure.unsupportedType }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count >= maximumSize { break }
                // 读到 </head> 就够了
                if kind == .page, byte == UInt8(ascii: ">"), data.suffix(headEnd.count).lowercased() == headEnd {
                    break
                }
            }
            return Response(data: data, url: http.url ?? url, charset: http.textEncodingName)
        }
    }

    private static let headEnd = Data("</head>".utf8)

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

extension Data {
    fileprivate func lowercased() -> Data {
        Data(map { (65...90).contains($0) ? $0 + 32 : $0 })
    }
}
