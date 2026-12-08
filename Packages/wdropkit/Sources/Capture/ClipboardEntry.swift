import AppKit
import Core
import ImageIO
import Storage
import UniformTypeIdentifiers

/// 一次复制整理成的剪贴板条目，交给 `AppDatabase.saveClipboardItem` 保存。
public struct ClipboardEntry: Sendable {
    public var item: Item
    public var representations: [Representation.Content]
    /// 一次复制多个文件时的子条目（ST-05）。
    public var files: [Item]
}

extension ClipboardEntry {
    /// 标题最多保留的字数。
    static let maximumTitleLength = 200
    /// 写入全文索引的文字最多保留的字数，更长的部分搜不到。
    static let maximumSearchTextLength = 100_000
    /// 内容过大时生成的预览图的最大边长（CB-06）。
    static let previewImageSize = 1_024

    /// 按 PRD-04 §3「类型判定」整理。只有空白字符的文字等不值得记录的内容返回 nil（PRD-04 §7）。
    /// 会创建文件书签、生成预览图，应在后台调用。
    public init?(_ snapshot: ClipboardSnapshot, at date: Date = .now) {
        if !snapshot.fileURLs.isEmpty {
            self.init(files: snapshot.fileURLs, snapshot: snapshot, at: date)
            return
        }

        var formats = snapshot.formats
        let textFormats = formats + (snapshot.oversizedText.map { [$0] } ?? [])
        let types = Set(textFormats.map(\.type))

        // CB-03、CB-22：给缺少纯文本的每一项补充完整文字，保留 itemIndex，不能用截短的 searchText 粘贴。
        // 没有文字的项（只有附件或图片）不补空的纯文本，否则同一次复制中其他项的文字会被当成没有内容。
        for (index, sources) in Dictionary(grouping: textFormats, by: \.itemIndex).sorted(by: { $0.key < $1.key }) {
            if !formats.contains(where: { $0.itemIndex == index && $0.type == UTType.utf8PlainText.identifier }),
                let text = Self.plainText(in: sources), !text.allSatisfy(\.isWhitespace)
            {
                formats.append(.init(itemIndex: index, type: UTType.utf8PlainText.identifier, data: Data(text.utf8)))
            }
        }
        formats.sort { $0.itemIndex < $1.itemIndex }
        let text = Self.plainText(in: formats)
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let kind: ItemKind
        var title = ""
        var searchText = ""
        if let hex = Self.colorHex(text: trimmed, formats: formats) {
            kind = .color
            title = hex
            searchText = hex
        } else if !trimmed.isEmpty {
            if Self.isWebURL(trimmed) {
                kind = .link
            } else {
                kind = types.contains(where: Self.isRichTextType) ? .richText : .text
            }
            title = Self.firstLine(of: trimmed)
            searchText = String(trimmed.prefix(Self.maximumSearchTextLength))
        } else if types.contains(where: Self.isImageType) || snapshot.oversizedImage != nil {
            kind = .image
        } else {
            return nil
        }

        // CB-06：放不下全部格式时，保留放得下的格式，纯文本优先；补出的纯文本也计入同一个上限。
        // 只有一种完整的图片都放不下时，才改存缩小的预览图（D-27）。
        let fitted = Self.fit(formats, maximumSize: snapshot.maximumItemSize)
        formats = fitted.formats
        let keepsFullImage = formats.contains { Self.isImageType($0.type) }
        if kind == .image, !keepsFullImage,
            let image = snapshot.formats.first(where: { Self.isImageType($0.type) })?.data ?? snapshot.oversizedImage,
            let preview = Self.previewPNG(of: image), preview.count <= fitted.remainingSize
        {
            formats.append(.init(itemIndex: 0, type: UTType.png.identifier, data: preview))
        }
        guard !formats.isEmpty else { return nil }
        // 只在内容确实不完整时标注「内容过大，仅保存预览」：文字被截短、图片只剩预览、富文本只剩纯文本
        let isPreviewOnly =
            fitted.truncatesText || (kind == .image && !keepsFullImage)
            || (kind == .richText && !formats.contains { Self.isRichTextType($0.type) })

        var item = Item(
            zone: .clipboard, storage: .copy, kind: kind, title: title, searchText: searchText,
            sourceApp: snapshot.sourceApp, sourceAppName: snapshot.sourceAppName, createdAt: date)
        item.contentHash = ContentFingerprint.hash(formats)
        item.isPreviewOnly = isPreviewOnly
        // CB-15：卡号、密钥等敏感内容打码显示、不发送给分类服务、按设置自动删除
        item.isSensitive = [.text, .richText, .link].contains(kind) && SensitiveContent.contains(in: searchText)
        self.init(item: item, representations: formats, files: [])
    }

    /// ST-26、ST-27：用户在 wdrop 中写的文字，按复制的文字同样判定类型（PRD-00 §8.3）。没有来源 App；
    /// 用户写的内容不受单条大小上限影响（CB-06 只针对剪贴板）。只有空白字符时返回 nil。
    public init?(text: String, at date: Date = .now) {
        var snapshot = ClipboardSnapshot(
            formats: [.init(itemIndex: 0, type: UTType.utf8PlainText.identifier, data: Data(text.utf8))])
        snapshot.maximumItemSize = .max
        self.init(snapshot, at: date)
    }

    /// CB-08：Finder 中复制的文件记录为引用条目；一次复制多个文件时记录为一个堆（PRD-04 §7）。
    private init(files urls: [URL], snapshot: ClipboardSnapshot, at date: Date) {
        let files = urls.map { url in
            var file = Item(
                zone: .clipboard, storage: .reference, kind: ItemKind(fileType: Self.fileType(of: url)),
                title: url.lastPathComponent, searchText: url.path(percentEncoded: false),
                sourceApp: snapshot.sourceApp, sourceAppName: snapshot.sourceAppName, createdAt: date)
            file.bookmark = try? FileBookmark.make(for: url)
            file.lastKnownPath = url.path(percentEncoded: false)
            file.health = .ok
            return file
        }
        let paths = files.compactMap(\.lastKnownPath)
        if var file = files.first, files.count == 1 {
            file.contentHash = ContentFingerprint.hash(filePaths: paths)
            self.init(item: file, representations: [], files: [])
            return
        }
        // 堆的类型：全部是同一种类型时用这种类型，否则为「其他文件」
        let kinds = Set(files.map(\.kind))
        var stack = Item(
            zone: .clipboard, storage: .reference, kind: kinds.count == 1 ? kinds.first! : .file,
            title: files.map(\.title).joined(separator: ", ").prefix(Self.maximumTitleLength).description,
            searchText: paths.joined(separator: "\n").prefix(Self.maximumSearchTextLength).description,
            sourceApp: snapshot.sourceApp, sourceAppName: snapshot.sourceAppName, createdAt: date)
        stack.contentHash = ContentFingerprint.hash(filePaths: paths)
        stack.health = .ok
        self.init(item: stack, representations: [], files: files)
    }

    // MARK: - 判定

    static func plainText(in formats: [Representation.Content]) -> String? {
        if let data = formats.first(where: { $0.type == UTType.utf8PlainText.identifier })?.data {
            return String(decoding: data, as: UTF8.self)
        }
        if let data = formats.first(where: { $0.type == UTType.utf16PlainText.identifier })?.data,
            let text = Representation.decodeUTF16(data, external: false)
        {
            return text
        }
        if let data = formats.first(where: { $0.type == UTType.utf16ExternalPlainText.identifier })?.data,
            let text = Representation.decodeUTF16(data, external: true)
        {
            return text
        }
        if let data = formats.first(where: { $0.type == UTType.plainText.identifier })?.data,
            let text = Representation.decodePlainText(data)
        {
            return text
        }
        if let data = formats.first(where: { $0.type == UTType.url.identifier })?.data,
            let text = Representation.decodeNonFileURL(data)
        {
            return text
        }
        // 只有 RTF、没有纯文本时，从 RTF 中取出文字
        if let data = formats.first(where: { $0.type == UTType.rtf.identifier })?.data,
            let text = NSAttributedString(rtf: data, documentAttributes: nil)?.string
        {
            return text
        }
        // CB-27：只有 RTFD 的一段也补上纯文本，查看窗口和粘贴纯文本用同一份正文；附件的占位符不算文字，
        // 只有附件时继续尝试同一项的 HTML
        if let data = formats.first(where: { $0.type == UTType.flatRTFD.identifier })?.data,
            let text = NSAttributedString(rtfd: data, documentAttributes: nil)?.string.replacing("\u{FFFC}", with: ""),
            !text.allSatisfy(\.isWhitespace)
        {
            return text
        }
        if let data = formats.first(where: { $0.type == UTType.html.identifier })?.data {
            return HTMLText.rawPlainText(from: data)
        }
        return nil
    }

    static func isRichTextType(_ type: String) -> Bool {
        [UTType.rtf, .html, .flatRTFD].contains { $0.identifier == type }
    }

    static func isImageType(_ type: String) -> Bool {
        UTType(type)?.conforms(to: .image) ?? false
    }

    /// 单个合法的网址：只有 http / https，没有空白字符（PRD-00 §8.3）。
    static func isWebURL(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace), let components = URLComponents(string: text),
            let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = components.host, !host.isEmpty
        else { return false }
        return true
    }

    /// 系统颜色数据，或文字恰好是 `#RRGGBB` / `#RGB`（PRD-00 §8.3）。返回大写的 HEX 值。
    static func colorHex(text: String, formats: [Representation.Content]) -> String? {
        if text.wholeMatch(of: /#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})/) != nil {
            return text.uppercased()
        }
        guard let data = formats.first(where: { $0.type == NSPasteboard.PasteboardType.color.rawValue })?.data,
            let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data),
            let rgb = color.usingColorSpace(.sRGB)
        else { return nil }
        let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .map { Int(($0 * 255).rounded()).clamped(to: 0...255) }
        return "#" + components.map { String(format: "%02X", $0) }.joined()
    }

    static func firstLine(of text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return String(line.trimmingCharacters(in: .whitespaces).prefix(maximumTitleLength))
    }

    static func fileType(of url: URL) -> UTType {
        (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension) ?? .data
    }

    // MARK: - 预览

    /// CB-06：在上限内保留尽量多的格式。先放纯文本，文字本身放不下时截到合法的 UTF-8 边界；
    /// 再按原来的顺序放其他格式，放不下的跳过。保留下来的格式仍按原来的顺序排列。
    static func fit(
        _ formats: [Representation.Content], maximumSize: Int
    ) -> (formats: [Representation.Content], truncatesText: Bool, remainingSize: Int) {
        var remaining = max(0, maximumSize)
        var kept: [Representation.Content?] = Array(repeating: nil, count: formats.count)
        var truncatesText = false
        for isPlainText in [true, false] {
            for (index, format) in formats.enumerated()
            where (format.type == UTType.utf8PlainText.identifier) == isPlainText {
                if format.data.count <= remaining {
                    kept[index] = format
                    remaining -= format.data.count
                } else if isPlainText {
                    let text = String(decoding: format.data, as: UTF8.self)
                    var data = Data(text.utf8.prefix(remaining))
                    // text 的 UTF-8 合法，只可能在最后一个字符中间截断，最多移除三个字节。
                    while String(data: data, encoding: .utf8) == nil {
                        data.removeLast()
                    }
                    truncatesText = true
                    guard !data.isEmpty else { continue }
                    kept[index] = .init(itemIndex: format.itemIndex, type: format.type, data: data)
                    remaining -= data.count
                }
            }
        }
        return (kept.compactMap { $0 }, truncatesText, remaining)
    }

    static func previewPNG(of image: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: previewImageSize,
                ] as CFDictionary)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
