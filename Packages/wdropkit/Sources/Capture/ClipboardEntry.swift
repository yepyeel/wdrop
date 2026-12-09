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
        item.isSensitive =
            (kind == .text || kind == .richText || kind == .link) && SensitiveContent.contains(in: searchText)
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
        type == UTType.rtf.identifier || type == UTType.html.identifier || type == UTType.flatRTFD.identifier
    }

    static func isImageType(_ type: String) -> Bool {
        UTType(type)?.conforms(to: .image) ?? false
    }

    /// 单个合法的网址：只有 http / https，没有空白字符（PRD-00 §8.3）。
    static func isWebURL(_ text: String) -> Bool {
        // 极速 ASCII 前缀过滤，跳过绝大多数普通文本的 URLComponents 分配。
        let utf8 = text.utf8
        guard utf8.count >= 8 else { return false }
        var it = utf8.makeIterator()
        guard let b0 = it.next(), (b0 | 0x20) == 0x68,  // h
            let b1 = it.next(), (b1 | 0x20) == 0x74,  // t
            let b2 = it.next(), (b2 | 0x20) == 0x74,  // t
            let b3 = it.next(), (b3 | 0x20) == 0x70,  // p
            let b4 = it.next()
        else { return false }
        if b4 == 0x3A {
            // http:
        } else if (b4 | 0x20) == 0x73, let b5 = it.next(), b5 == 0x3A {
            // https:
        } else {
            return false
        }
        guard !text.contains(where: \.isWhitespace), let components = URLComponents(string: text),
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty
        else { return false }
        return true
    }

    /// 系统颜色数据，或文字恰好是 `#RRGGBB` / `#RGB`（PRD-00 §8.3）。返回大写的 HEX 值。
    static func colorHex(text: String, formats: [Representation.Content]) -> String? {
        let utf8 = text.utf8
        if utf8.count == 4 || utf8.count == 7, utf8.first == 0x23,
            utf8.dropFirst().allSatisfy({
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66)
            })
        {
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
        guard let start = text.firstIndex(where: { !$0.isNewline }) else {
            return String(text.trimmingCharacters(in: .whitespaces).prefix(maximumTitleLength))
        }
        let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
        return String(text[start..<end].trimmingCharacters(in: .whitespaces).prefix(maximumTitleLength))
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
                    // text 的 UTF-8 已合法，O(1) 回退最多 3 字节到合法标量边界，无需重复校验整段大文本。
                    let data = utf8Prefix(of: text, maxBytes: remaining)
                    truncatesText = true
                    guard !data.isEmpty else { continue }
                    kept[index] = .init(itemIndex: format.itemIndex, type: format.type, data: data)
                    remaining -= data.count
                }
            }
        }
        return (kept.compactMap { $0 }, truncatesText, remaining)
    }

    private static func utf8Prefix(of validUTF8: String, maxBytes: Int) -> Data {
        guard maxBytes > 0 else { return Data() }
        let utf8 = validUTF8.utf8
        if utf8.count <= maxBytes { return Data(utf8) }
        return validUTF8.utf8.withContiguousStorageIfAvailable { buffer in
            var cut = maxBytes
            // 如果紧接在截断点后的字节是 UTF-8 延续字节（10xxxxxx），回退到该字符首字节之前。
            if (buffer[cut] & 0xC0) == 0x80 {
                while cut > 0 && (buffer[cut - 1] & 0xC0) == 0x80 { cut -= 1 }
                if cut > 0 { cut -= 1 }
            }
            guard cut > 0, let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: cut)
        }
            ?? {
                let raw = Array(utf8)
                var cut = maxBytes
                if (raw[cut] & 0xC0) == 0x80 {
                    while cut > 0 && (raw[cut - 1] & 0xC0) == 0x80 { cut -= 1 }
                    if cut > 0 { cut -= 1 }
                }
                return Data(raw[..<cut])
            }()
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
