import Core
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Extraction

/// 网页标题和网站图标（CB-09、D-37）。不联网：网页由测试提供。
struct LinkMetadataTests {
    private let page = URL(string: "https://example.com/blog/post?id=1")!

    @Test func parsesTitleAndIconsFromHead() {
        let html = """
            <!doctype html><html><head>
            <meta charset="utf-8">
            <title>
              第一篇文章 &amp; 笔记 · Example
            </title>
            <meta property="og:title" content="不用这个">
            <link rel="mask-icon" href="/mask.svg" color="#000">
            <link rel="icon" type="image/svg+xml" href="/icon.svg">
            <link rel="icon" sizes="16x16" href="/icon-16.png">
            <link rel="icon" sizes="32x32" href="icon-32.png">
            <link rel="apple-touch-icon" href="https://example.com/touch.png">
            </head><body><p>正文
            """
        let metadata = LinkMetadata.parse(Data(html.utf8), url: page)

        #expect(metadata.title == "第一篇文章 & 笔记 · Example")
        #expect(
            metadata.iconURLs.map(\.absoluteString) == [
                "https://example.com/touch.png",
                "https://example.com/blog/icon-32.png",
                "https://example.com/icon-16.png",
                "https://example.com/favicon.ico",
            ])
    }

    @Test func usesOpenGraphTitleAndBaseURL() {
        let html = """
            <html><head><base href="https://example.com/assets/">
            <meta name="twitter:title" content="  分享 标题 ">
            <link rel="shortcut icon" href="favicon.png">
            </head></html>
            """
        let metadata = LinkMetadata.parse(Data(html.utf8), url: page)

        #expect(metadata.title == "分享 标题")
        #expect(metadata.iconURLs.first?.absoluteString == "https://example.com/assets/favicon.png")
    }

    /// D-37：绝对地址、协议相对地址和 <base> 都不能把图标请求带到其他主机。
    @Test func excludesThirdPartyIconsAndBases() {
        let html = """
            <html><head><base href="https://other.example/assets/">
            <link rel="icon" href="relative.png">
            <link rel="icon" href="https://tracking.example/pixel.png">
            <link rel="icon" href="//cdn.example.com/icon.png">
            <link rel="icon" href="https://example.com.evil.example/icon.png">
            <link rel="icon" href="https://example.com@evil.example/icon.png">
            <link rel="icon" href="https://EXAMPLE.COM/same-site.png">
            </head></html>
            """

        let metadata = LinkMetadata.parse(Data(html.utf8), url: page)

        #expect(
            metadata.iconURLs.map(\.absoluteString) == [
                "https://EXAMPLE.COM/same-site.png", "https://example.com/favicon.ico",
            ])
    }

    /// 中文网站常用 GBK；只下载了开头时，UTF-8 可能截断在一个字的中间。
    @Test func decodesDeclaredCharsetAndTruncatedText() throws {
        let gbk = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let html =
            #"<html><head><meta http-equiv="Content-Type" content="text/html; charset=gbk"><title>中文网站</title></head>"#
        let data = try #require(html.data(using: gbk))
        #expect(LinkMetadata.parse(data, url: page).title == "中文网站")

        let truncated = Data("<html><head><title>截断的标题</title><meta name=\"x\" content=\"中".utf8).dropLast(1)
        #expect(LinkMetadata.parse(truncated, url: page).title == "截断的标题")
    }

    @Test func notAWebPageStillHasTheSiteFavicon() {
        let metadata = LinkMetadata.parse(Data(), url: page)
        #expect(metadata.title == nil)
        #expect(metadata.iconURLs.map(\.absoluteString) == ["https://example.com/favicon.ico"])
    }

    @Test func iconsAreScaledDownToPNG() throws {
        let png = try #require(SiteIcon.png(from: Self.image(size: 180)))
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == SiteIcon.pixelSize)
        #expect(SiteIcon.png(from: Data("<svg/>".utf8)) == nil)
    }

    /// 测试用的纯色 PNG。
    static func image(size: Int) -> Data {
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }
}

/// 链接标题的后台获取（CB-09）：不联网，网页和图标由测试提供。
struct LinkMetadataServiceTests {
    private let database: AppDatabase
    private let since = Date(timeIntervalSince1970: 1_793_000_000)

    init() throws {
        database = try AppDatabase.inMemory()
    }

    /// D-46、D-90：开启之前放进来的链接，钉住或粘贴移到最前之后也不能被访问（D-13）。
    @Test func movingAnOlderLinkDoesNotQueueIt() throws {
        let pinned = try link("https://example.com/pinned", minutes: -5)
        let pasted = try link("https://example.com/pasted", minutes: -5)
        try database.move([pinned.id], to: .library, at: since.addingTimeInterval(600))
        try database.markUsed(pasted.id, at: since.addingTimeInterval(600), movesToFront: true)

        #expect(try database.linksNeedingMetadata(since: since, limit: 10).isEmpty)
        #expect(try database.linkNeedingMetadata(id: pinned.id, since: since) == nil)
    }

    private func link(
        _ url: String, minutes: Int = 1, isSensitive: Bool = false, sourceApp: String? = nil, zone: Zone = .clipboard
    ) throws -> Item {
        var item = Item(
            zone: zone, kind: .link, title: url, searchText: url, sourceApp: sourceApp,
            createdAt: since.addingTimeInterval(Double(minutes) * 60))
        item.isSensitive = isSensitive
        return try database.insert(item)
    }

    /// 按网址返回内容；没有列出的网址按 404 处理。记下访问过的网址。
    private final class Pages: @unchecked Sendable {
        var responses: [String: Result<LinkLoader.Response, any Error>] = [:]
        var onLoad: (@Sendable (URL, LinkLoader.Kind) throws -> Void)?
        private(set) var visited: [String] = []
        private let lock = NSLock()

        var loader: LinkLoader {
            LinkLoader { url, kind, _ in
                try self.onLoad?(url, kind)
                return try self.lock.withLock {
                    self.visited.append(url.absoluteString)
                    guard let response = self.responses[url.absoluteString] else {
                        throw LinkLoader.Failure.badStatus(404)
                    }
                    return try response.get()
                }
            }
        }

        func page(_ url: String, html: String, redirectedTo final: String? = nil) {
            responses[url] = .success(.init(data: Data(html.utf8), url: URL(string: final ?? url)!))
        }

        func icon(_ url: String) {
            responses[url] = .success(.init(data: LinkMetadataTests.image(size: 32), url: URL(string: url)!))
        }
    }

    private func service(_ pages: Pages, ignoredApps: Set<String> = []) -> LinkMetadataService {
        LinkMetadataService(database: database, since: since, ignoredApps: ignoredApps, loader: pages.loader)
    }

    @Test func savesTitleAndCachesIconPerHost() async throws {
        let first = try link("https://example.com/a")
        let second = try link("https://example.com/b", minutes: 2)
        let pages = Pages()
        pages.page("https://example.com/a", html: "<html><head><title>文章 A</title></head>")
        pages.page("https://example.com/b", html: "<html><head><title>文章 B</title></head>")
        pages.icon("https://example.com/favicon.ico")

        #expect(await service(pages).processBacklog() == .finished)

        #expect(try database.item(id: first.id)?.title == "文章 A")
        #expect(try database.item(id: second.id)?.title == "文章 B")
        #expect(try database.item(id: first.id)?.searchText == "https://example.com/a", "网址仍然能搜到")
        #expect(try database.siteIcon(for: "example.com")?.data.isEmpty == false)
        #expect(pages.visited.filter { $0.hasSuffix("favicon.ico") }.count == 1, "同一个网站的图标只获取一次")
        #expect(try database.linksNeedingMetadata(since: since, limit: 10).isEmpty)
    }

    @Test func skipsSensitiveIgnoredAndEarlierLinks() async throws {
        let sensitive = try link("https://example.com/reset?token=abc", isSensitive: true)
        let ignored = try link("https://example.com/vault", sourceApp: "com.1password.1password")
        let earlier = try link("https://example.com/old", minutes: -10)
        let pages = Pages()

        #expect(await service(pages, ignoredApps: ["com.1password.1password"]).processBacklog() == .finished)

        #expect(pages.visited.isEmpty, "敏感内容、忽略的 App 和打开设置之前的链接都不访问")
        for item in [sensitive, ignored, earlier] {
            #expect(try database.item(id: item.id)?.linkFetchedAt == nil)
        }
    }

    enum Change: CaseIterable, Sendable {
        case sensitive, deleted, purged, ignored
    }

    /// CB-09、D-36、D-37：查询出一批之后，后续条目失去访问资格时不能继续访问旧快照。
    @Test(arguments: Change.allCases)
    func rechecksQueuedLinksBeforeRequest(_ change: Change) async throws {
        let later = try link("https://example.com/later", minutes: 1)
        let changed = try link("https://example.com/changed", minutes: 2)
        let first = try link("https://example.com/first", minutes: 3)
        let pages = Pages()
        for item in [first, changed, later] {
            pages.page(item.searchText, html: "<head><title>网页标题</title></head>")
        }
        pages.onLoad = { [database] url, kind in
            guard kind == .page, url.absoluteString == first.searchText else { return }
            switch change {
            case .sensitive: try database.setSensitive(true, for: [changed.id])
            case .deleted: try database.markDeleted([changed.id])
            case .purged: try database.deletePermanently([changed.id])
            case .ignored:
                var updated = changed
                updated.sourceApp = "com.example.ignored"
                try database.update(updated)
            }
        }

        #expect(await service(pages, ignoredApps: ["com.example.ignored"]).processBacklog() == .finished)

        #expect(!pages.visited.contains(changed.searchText))
        #expect(try database.item(id: changed.id)?.linkFetchedAt == nil)
        #expect(try database.item(id: later.id)?.title == "网页标题", "跳过失效条目后继续处理其他链接")
    }

    /// CB-09：网页请求已经开始后标记敏感，不能接着请求图标，也不能保存本次的标题或图标。
    @Test func stopsBeforeIconsWhenMarkedSensitiveDuringPageRequest() async throws {
        let item = try link("https://example.com/page")
        let pages = Pages()
        pages.page(item.searchText, html: "<head><title>标题</title><link rel=\"icon\" href=\"/icon.png\"></head>")
        pages.icon("https://example.com/icon.png")
        pages.onLoad = { [database] _, kind in
            if kind == .page { try database.setSensitive(true, for: [item.id]) }
        }

        #expect(await service(pages).processBacklog() == .finished)

        #expect(pages.visited == [item.searchText])
        #expect(try database.item(id: item.id)?.linkFetchedAt == nil)
        #expect(try database.item(id: item.id)?.title == item.title)
        #expect(try database.siteIcon(for: "example.com") == nil)
    }

    /// CB-09、D-36：一个图标请求期间标记敏感，不能继续尝试后面的图标或缓存本次响应。
    @Test func stopsBetweenIconCandidatesWhenMarkedSensitive() async throws {
        let item = try link("https://example.com/page")
        let pages = Pages()
        pages.page(item.searchText, html: "<head><link rel=\"icon\" href=\"/missing.png\"></head>")
        pages.icon("https://example.com/favicon.ico")
        pages.onLoad = { [database] _, kind in
            if kind == .image { try database.setSensitive(true, for: [item.id]) }
        }

        #expect(await service(pages).processBacklog() == .finished)

        #expect(pages.visited == [item.searchText, "https://example.com/missing.png"])
        #expect(try database.item(id: item.id)?.linkFetchedAt == nil)
        #expect(try database.siteIcon(for: "example.com") == nil)
    }

    /// CB-09：关闭开关会取消任务，取消后不能继续尝试图标，也不把链接记成已经获取。
    @Test func cancellationStopsBeforeIcons() async throws {
        let item = try link("https://example.com/page")
        let pages = Pages()
        pages.page(item.searchText, html: "<head><title>标题</title></head>")
        pages.onLoad = { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let service = service(pages)
        let task = Task { await service.processBacklog() }

        #expect(await task.value == .finished)

        #expect(pages.visited == [item.searchText])
        #expect(try database.item(id: item.id)?.linkFetchedAt == nil)
        #expect(try database.siteIcon(for: "example.com") == nil)
    }

    /// D-37：第三方图标不发请求；同站图标仍正常下载。
    @Test func neverRequestsThirdPartyIcons() async throws {
        let item = try link("https://example.com/page")
        let pages = Pages()
        pages.page(
            item.searchText,
            html: """
                <head><title>标题</title><link rel="apple-touch-icon" href="https://tracking.example/pixel.png">
                <link rel="icon" href="/icon.png"></head>
                """)
        pages.icon("https://tracking.example/pixel.png")
        pages.icon("https://example.com/icon.png")

        #expect(await service(pages).processBacklog() == .finished)

        #expect(pages.visited == [item.searchText, "https://example.com/icon.png"])
        #expect(try database.siteIcon(for: "example.com")?.data.isEmpty == false)
    }

    @Test func failuresAreRecordedOnceButOfflineIsRetried() async throws {
        let broken = try link("https://broken.example.com/")
        let pages = Pages()

        #expect(await service(pages).processBacklog() == .finished)
        let item = try #require(try database.item(id: broken.id))
        #expect(item.linkFetchedAt != nil && item.title == "https://broken.example.com/", "打不开时保留网址作为标题")
        #expect(try database.siteIcon(for: "broken.example.com")?.data.isEmpty == true, "记下网站没有可用的图标")

        let offline = try link("https://offline.example.com/", minutes: 3)
        pages.responses["https://offline.example.com/"] = .failure(URLError(.notConnectedToInternet))
        #expect(await service(pages).processBacklog() == .offline)
        #expect(try database.item(id: offline.id)?.linkFetchedAt == nil, "断网时不记下获取过，之后再试")
    }

    @Test func keepsTitlesTheUserChanged() async throws {
        var renamed = try link("https://example.com/r")
        renamed.title = "我的书签"
        try database.update(renamed)
        let pages = Pages()
        pages.page("https://example.com/r", html: "<title>网页标题</title>")

        _ = await service(pages).processBacklog()

        #expect(try database.item(id: renamed.id)?.title == "我的书签")
    }

    /// D-13：清空剪贴板记录后，不留下访问过哪些网站的图标。
    @Test func clearingHistoryDeletesUnusedIcons() throws {
        _ = try link("https://kept.example.com/x", zone: .library)
        _ = try link("https://gone.example.com/x")
        try database.saveSiteIcon(Data([1]), for: "kept.example.com")
        try database.saveSiteIcon(Data([1]), for: "gone.example.com")

        try database.clearClipboardHistory(since: nil)

        #expect(try database.siteIcon(for: "kept.example.com") != nil)
        #expect(try database.siteIcon(for: "gone.example.com") == nil)
    }
}
