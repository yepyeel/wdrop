import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 网页的标题和网站图标的地址（CB-09、SH-20）。只解析下载到的 `<head>`，不加载网页中的任何资源（D-13）。
public struct LinkMetadata: Equatable, Sendable {
    /// 标题最多保留的字数，和剪贴板条目的标题一致。
    static let maximumTitleLength = 200

    public var title: String?
    /// 网站图标的候选地址：先是苹果触控图标（尺寸大），再是普通图标（大的在前），最后是网站根目录的 /favicon.ico。
    public var iconURLs: [URL]

    /// `url` 是跳转后的最终地址，相对地址据此补全；`charset` 是响应头中的编码。
    public static func parse(_ data: Data, url: URL, charset: String? = nil) -> LinkMetadata {
        var metadata = LinkMetadata(title: nil, iconURLs: [])
        if let html = decode(data, charset: charset),
            let document = try? XMLDocument(
                xmlString: head(of: html), options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
            let root = document.rootElement()
        {
            var elements: [XMLElement] = []
            collect(root, into: &elements)
            metadata.title = title(in: elements)
            metadata.iconURLs = iconURLs(in: elements, base: baseURL(in: elements, page: url), page: url)
        }
        if let favicon = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL,
            !metadata.iconURLs.contains(favicon)
        {
            metadata.iconURLs.append(favicon)
        }
        return metadata
    }

    // MARK: - 解码

    /// 先按响应头或 `<meta charset>` 中的编码，再试 UTF-8。只下载了网页的开头，结尾可能截断在一个字的中间。
    static func decode(_ data: Data, charset: String?) -> String? {
        let declared = charset ?? declaredCharset(in: data)
        var encodings: [String.Encoding] = []
        if let declared {
            let encoding = CFStringConvertIANACharSetNameToEncoding(declared as CFString)
            if encoding != kCFStringEncodingInvalidId {
                encodings.append(String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
            }
        }
        encodings.append(.utf8)
        for encoding in encodings {
            for dropped in 0...3 where data.count > dropped {
                if let text = String(data: data.dropLast(dropped), encoding: encoding) {
                    return text
                }
            }
        }
        return String(data: data, encoding: .isoLatin1)
    }

    /// `<meta charset="gbk">` 或 `<meta http-equiv="Content-Type" content="text/html; charset=gbk">`。
    private static func declaredCharset(in data: Data) -> String? {
        let prefix = String(decoding: data.prefix(4_096), as: UTF8.self)
        return prefix.firstMatch(of: /(?i)charset\s*=\s*["']?([A-Za-z0-9_\-]+)/).map { String($0.output.1) }
    }

    /// 只解析 `<head>`：标题和图标都在这里，`<body>` 可能很长。
    private static func head(of html: String) -> String {
        guard let end = html.range(of: "</head>", options: .caseInsensitive) else { return html }
        return String(html[..<end.upperBound]) + "</html>"
    }

    // MARK: - 元素

    /// D-37：只访问原链接的主机；子域名也不自动放行。允许同一主机从 HTTP 跳到 HTTPS。
    static func isSameSite(_ url: URL, as page: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
            let host = url.host()?.lowercased(), !host.isEmpty,
            let pageHost = page.host()?.lowercased()
        else { return false }
        return host == pageHost
    }

    private static func collect(_ node: XMLNode, into elements: inout [XMLElement]) {
        guard let element = node as? XMLElement else { return }
        if ["title", "meta", "link", "base"].contains(name(of: element)) {
            elements.append(element)
        }
        for child in element.children ?? [] {
            collect(child, into: &elements)
        }
    }

    private static func name(of element: XMLElement) -> String {
        (element.localName ?? element.name ?? "").lowercased()
    }

    private static func attribute(_ name: String, of element: XMLElement) -> String? {
        element.attributes?.first { ($0.localName ?? $0.name ?? "").lowercased() == name }?.stringValue
    }

    /// `<title>`，没有时用 Open Graph 或 Twitter 的标题。连续的空白合成一个空格。
    private static func title(in elements: [XMLElement]) -> String? {
        let candidates =
            elements.filter { name(of: $0) == "title" }.map { $0.stringValue ?? "" }
            + elements.filter { name(of: $0) == "meta" }.compactMap { meta -> String? in
                let key = (attribute("property", of: meta) ?? attribute("name", of: meta))?.lowercased()
                return key == "og:title" || key == "twitter:title" ? attribute("content", of: meta) : nil
            }
        for candidate in candidates {
            let title = candidate.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !title.isEmpty {
                return String(title.prefix(maximumTitleLength))
            }
        }
        return nil
    }

    private static func baseURL(in elements: [XMLElement], page: URL) -> URL {
        elements.first { name(of: $0) == "base" }
            .flatMap { attribute("href", of: $0) }
            .flatMap { URL(string: $0, relativeTo: page)?.absoluteURL } ?? page
    }

    /// 系统解码不了 SVG，跳过 SVG 图标和 Safari 的单色图标（mask-icon）。
    private static func iconURLs(in elements: [XMLElement], base: URL, page: URL) -> [URL] {
        var icons: [(url: URL, rank: Int, size: Int)] = []
        for link in elements where name(of: link) == "link" {
            guard let rel = attribute("rel", of: link)?.lowercased().split(separator: " "),
                let href = attribute("href", of: link)?.trimmingCharacters(in: .whitespaces), !href.isEmpty,
                let url = URL(string: href, relativeTo: base)?.absoluteURL,
                isSameSite(url, as: page),
                attribute("type", of: link)?.lowercased().contains("svg") != true,
                url.pathExtension.lowercased() != "svg"
            else { continue }
            let rank =
                if rel.contains(where: { $0.hasPrefix("apple-touch-icon") }) {
                    0
                } else if rel.contains("icon") {
                    1
                } else {
                    -1
                }
            guard rank >= 0 else { continue }
            // sizes="32x32"，取最大的一个；没写时当作很小
            let size =
                attribute("sizes", of: link)?.lowercased().split(separator: " ")
                .compactMap { $0.split(separator: "x").first.flatMap { Int($0) } }.max() ?? 0
            icons.append((url, rank, size))
        }
        return icons.sorted { ($0.rank, -$0.size) < ($1.rank, -$1.size) }.map(\.url)
    }
}

/// 网站图标缩小后保存（SH-20）。
enum SiteIcon {
    /// 保存的边长：卡片上显示 26 pt，Retina 屏上为 2 倍，留一点余量。
    static let pixelSize = 64

    /// 取图片中最大的一帧（.ico 中有多种尺寸），缩小后编码为 PNG。不是图片时返回 nil。
    static func png(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
        else { return nil }
        let index = (0..<CGImageSourceGetCount(source)).max { width(at: $0, in: source) < width(at: $1, in: source) }
        guard
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, index ?? 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixelSize,
                ] as CFDictionary)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private static func width(at index: Int, in source: CGImageSource) -> Int {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
    }
}
