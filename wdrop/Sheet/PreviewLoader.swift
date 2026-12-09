import AppKit
import Core
import CoreImage
import ImageIO
import QuickLookThumbnailing
import Storage
import UniformTypeIdentifiers

/// 卡片预览用到的图片和文字（SH-20、SH-21）：在后台生成，缓存在内存中。
final class PreviewLoader {
    /// 图片预览：缩小后的图片和原图的像素尺寸（卡片底部显示，PRD-01 §5）。
    struct Image {
        let image: NSImage
        let pixelSize: CGSize?
        /// 实际生成的解码位图大小；不是压缩文件大小，也不包含视图或系统额外分配。
        let decodedByteCount: Int
    }

    /// PRD-00 §13、D-95：Sheet 和管理窗口共用加载器，两类图片分别按解码字节数限制。
    static let thumbnailBudget = 48 * 1_024 * 1_024
    nonisolated static let largePreviewBudget = 32 * 1_024 * 1_024

    /// 预览图的最大像素边长：卡片宽 196 pt，Retina 屏上为 2 倍，留一点余量。
    nonisolated static let thumbnailPixelSize = 480
    /// 富文本预览的字号，和纯文本一致。
    nonisolated static let textSize: CGFloat = 12.5

    let library: Library
    var database: AppDatabase { library.database }
    private let thumbnails = ImageCache(byteLimit: thumbnailBudget, countLimit: 200)
    private let largePreviews = ImageCache(byteLimit: largePreviewBudget, countLimit: 50)
    private var largePreviewGeneration = 0
    private var acceptsLargePreviews = false
    private var contentGeneration = 0
    private var acceptsContent = true
    private var thumbnailRequests: [UUID: QLThumbnailGenerator.Request] = [:]
    /// SH-11：卡片正文和尺寸说明会同时请求同一张图，共用解码任务。
    private var imageLoads: [String: ImageLoad] = [:]
    private final class ImageLoad {
        let task: Task<Image?, Never>
        let isLargePreview: Bool
        var waiters: Set<UUID> = []

        init(task: Task<Image?, Never>, isLargePreview: Bool) {
            self.task = task
            self.isLargePreview = isLargePreview
        }
    }
    private let richTexts = NSCache<NSString, CachedAttributedString>()
    /// CB-27、D-105：查看窗口中按原格式排版的富文本。带图片的不缓存，见 `richDocument(for:limit:)`。
    private let richDocuments = NSCache<NSString, NSAttributedString>()
    private let codes = NSCache<NSString, CachedOptionalAttributedString>()
    private var appIcons: [String: NSImage] = [:]
    /// CB-09：网站图标同样限制数量，浏览过的域名不能一直占用内存。
    private let siteIcons = NSCache<NSString, SiteIcon>()
    private var appTints: [String: NSColor] = [:]

    private nonisolated final class SiteIcon {
        let image: NSImage
        let fetchedAt: Date
        init(image: NSImage, fetchedAt: Date) {
            self.image = image
            self.fetchedAt = fetchedAt
        }
    }

    init(library: Library) {
        self.library = library
        richTexts.countLimit = 200
        richDocuments.countLimit = 8
        codes.countLimit = 50
        siteIcons.countLimit = 200
    }

    // MARK: - 来源 App（SH-21）

    func appIcon(for bundleID: String) -> NSImage? {
        guard acceptsContent else { return nil }
        if let icon = appIcons[bundleID] {
            return icon
        }
        let icon: NSImage
        if bundleID == Bundle.main.bundleIdentifier {
            // SH-21、SH-12：和应用的系统图标共用当前包里的资源。
            icon = ApplicationIcon.image
        } else {
            let url =
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            guard let url else { return nil }
            icon = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
        }
        appIcons[bundleID] = icon
        return icon
    }

    /// 卡片头部的底色：来源 App 图标的平均颜色（Q-06 的方案 B）。
    func tint(for bundleID: String) -> NSColor? {
        guard acceptsContent else { return nil }
        if let tint = appTints[bundleID] {
            return tint
        }
        guard let icon = appIcon(for: bundleID) else { return nil }
        let tint = Self.averageColor(of: icon)
        appTints[bundleID] = tint
        return tint
    }

    private static func averageColor(of image: NSImage) -> NSColor? {
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: 1, height: 1))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.colorAt(x: 0, y: 0)
    }

    // MARK: - 网站图标（SH-20、CB-09）

    /// 获取过的网站图标；没有获取过或网站没有可用的图标时返回 nil。
    func siteIcon(for host: String) -> NSImage? {
        guard acceptsContent else { return nil }
        let key = host as NSString
        // CB-09、D-13：缓存命中也核对记录，清理历史或重新获取后不再返回旧图标。
        // 只读时间戳，正常命中不读取或解码图片数据。
        guard let fetchedAt = try? database.siteIconFetchedAt(for: host) else {
            siteIcons.removeObject(forKey: key)
            return nil
        }
        if let cached = siteIcons.object(forKey: key), cached.fetchedAt == fetchedAt {
            return cached.image
        }
        guard let stored = try? database.siteIcon(for: host), !stored.data.isEmpty,
            let icon = NSImage(data: stored.data)
        else {
            siteIcons.removeObject(forKey: key)
            return nil
        }
        siteIcons.setObject(SiteIcon(image: icon, fetchedAt: stored.fetchedAt), forKey: key)
        return icon
    }

    // MARK: - 图片和文件

    /// SH-11、D-97：闲置时停止接纳加载结果，清空浏览产生的全部缓存。
    /// 正在同步解码的任务无法中途停止，完成后通过世代检查丢弃结果。
    func releaseIdleCaches() {
        acceptsContent = false
        contentGeneration &+= 1
        cancelImageLoads()
        for request in thumbnailRequests.values {
            QLThumbnailGenerator.shared.cancel(request)
        }
        thumbnailRequests.removeAll()
        thumbnails.removeAll()
        releaseLargePreviews()
        richTexts.removeAllObjects()
        richDocuments.removeAllObjects()
        codes.removeAllObjects()
        siteIcons.removeAllObjects()
        appIcons.removeAll()
        appTints.removeAll()
    }

    func resumeLoading() {
        acceptsContent = true
    }

    /// D-95：每次打开都隔离之前的加载结果；缩略图不受大预览的开关影响。
    func beginLargePreview() {
        largePreviewGeneration &+= 1
        cancelImageLoads(largeOnly: true)
        acceptsLargePreviews = true
    }

    /// 开始关闭时阻止晚到的结果；已有图片可保留到退场动画结束。
    func stopLargePreviewLoading() {
        largePreviewGeneration &+= 1
        acceptsLargePreviews = false
        cancelImageLoads(largeOnly: true)
    }

    func releaseLargePreviews() {
        stopLargePreviewLoading()
        largePreviews.removeAll()
    }

    struct CacheStatistics {
        let bytes: Int
        let count: Int
    }

    var thumbnailCacheStatistics: CacheStatistics { thumbnails.statistics }
    var largePreviewCacheStatistics: CacheStatistics { largePreviews.statistics }
    var activeImageLoadCount: Int { imageLoads.count }
    #if DEBUG
        private(set) var imageLoadStartCount = 0
    #endif

    private func cancelImageLoads(largeOnly: Bool = false) {
        let keys = imageLoads.compactMap { key, load in
            !largeOnly || load.isLargePreview ? key : nil
        }
        for key in keys {
            imageLoads.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func finishWaiting(_ waiter: UUID, for key: String, load: ImageLoad) {
        // SH-11、SH-12：取消回调与正常返回可能先后到达，每个调用方只离开一次。
        guard load.waiters.remove(waiter) != nil, load.waiters.isEmpty else { return }
        load.task.cancel()
        // 同 key 已经重开时，只清除自己等待的旧任务。
        if imageLoads[key] === load { imageLoads[key] = nil }
    }

    /// 图片条目用保存的图片格式生成；文件条目用 Quick Look 缩略图（SH-20）。
    /// `maximumPixelSize` 是图片条目缩小后的最大边长，快速查看时用更大的尺寸。
    func image(for item: Item, maximumPixelSize: Int = thumbnailPixelSize) async -> Image? {
        guard !Task.isCancelled, acceptsContent else { return nil }
        let contentGeneration = contentGeneration
        let isLargePreview = maximumPixelSize > Self.thumbnailPixelSize
        guard !isLargePreview || acceptsLargePreviews else { return nil }
        let generation = largePreviewGeneration
        let cache = isLargePreview ? largePreviews : thumbnails
        let key =
            "\(item.id)-\(item.contentHash ?? "")-\(item.blobHash ?? "")-\(item.lastKnownPath ?? "")-\(maximumPixelSize)"
        if let cached = cache.image(for: key) { return cached }
        let load: ImageLoad
        if let existing = imageLoads[key] {
            load = existing
        } else {
            let task = Task { await self.loadImage(for: item, maximumPixelSize: maximumPixelSize) }
            load = ImageLoad(task: task, isLargePreview: isLargePreview)
            imageLoads[key] = load
            #if DEBUG
                imageLoadStartCount &+= 1
            #endif
        }
        let waiter = UUID()
        load.waiters.insert(waiter)
        defer { finishWaiting(waiter, for: key, load: load) }
        let image = await withTaskCancellationHandler {
            await load.task.value
        } onCancel: {
            // 单个调用方取消不影响其他等待者；最后一个离开时立刻取消共享任务，
            // 让尚未进入解码的卡片跳过工作，不必等整条队列跑完。
            Task { @MainActor [weak self] in
                self?.finishWaiting(waiter, for: key, load: load)
            }
        }
        // D-95：取消的卡片请求和已关闭/重开的预览，不能在解码完成后重新占住缓存。
        guard !Task.isCancelled, acceptsContent, contentGeneration == self.contentGeneration,
            !isLargePreview || (acceptsLargePreviews && generation == largePreviewGeneration)
        else { return nil }
        if let image {
            cache.insert(image, for: key)
        }
        return image
    }

    private func loadImage(for item: Item, maximumPixelSize: Int) async -> Image? {
        guard !Task.isCancelled else { return nil }
        if item.isFile, item.kind != .image || maximumPixelSize <= Self.thumbnailPixelSize {
            return await fileThumbnail(for: item)
        }
        let library = library
        let fileURL: URL? = item.isFile ? await Task.detached { library.currentURL(of: item) }.value : nil
        if item.isFile, fileURL == nil { return nil }
        guard
            let (thumbnail, pixelSize) = await Self.imageThumbnail(
                for: item, in: database, fileURL: fileURL, maximumPixelSize: maximumPixelSize), !Task.isCancelled
        else { return nil }
        return Image(
            image: NSImage(cgImage: thumbnail, size: .zero), pixelSize: pixelSize,
            decodedByteCount: thumbnail.bytesPerRow * thumbnail.height)
    }

    /// SH-12、D-95：大预览有专用通道，不排在卡片后面；全局最多一张缩略图与一张大图同时解码。
    private static func imageThumbnail(
        for item: Item, in database: AppDatabase, fileURL: URL?, maximumPixelSize: Int
    ) async -> (CGImage, CGSize?)? {
        let decoder =
            maximumPixelSize > thumbnailPixelSize
            ? PreviewImageDecoder.largePreviews : PreviewImageDecoder.thumbnails
        return await decoder.thumbnail(
            for: item, in: database, fileURL: fileURL, maximumPixelSize: maximumPixelSize)
    }

    private func fileThumbnail(for item: Item) async -> Image? {
        guard let url = currentURL(of: item) else { return nil }
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: 120, height: 120), scale: 2, representationTypes: .thumbnail)
        let requestID = UUID()
        thumbnailRequests[requestID] = request
        defer { thumbnailRequests[requestID] = nil }
        if let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
            let image = thumbnail.cgImage
            return Image(
                image: NSImage(cgImage: image, size: .zero), pixelSize: nil,
                decodedByteCount: image.bytesPerRow * image.height)
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
        guard let image = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            // 无法知道位图成本时照常显示，但不加入有字节预算的缓存。
            return Image(image: icon, pixelSize: nil, decodedByteCount: 0)
        }
        return Image(
            image: NSImage(cgImage: image, size: .zero), pixelSize: nil,
            decodedByteCount: image.bytesPerRow * image.height)
    }

    /// 文件现在的位置，只用于预览（D-11：库中的路径不交给其他 App）。
    func currentURL(of item: Item) -> URL? {
        library.currentURL(of: item)
    }

    /// 文件大小（PRD-01 §5）。库中的文件已经记下了大小；引用的文件读取它现在的大小，找不到时返回 nil。
    func fileSize(of item: Item) async -> Int64? {
        if item.storage != .reference, let byteSize = item.byteSize {
            return byteSize
        }
        guard let url = currentURL(of: item) else { return nil }
        return await Task.detached {
            (try? url.resourceValues(forKeys: [.totalFileSizeKey, .fileSizeKey])).flatMap {
                ($0.totalFileSize ?? $0.fileSize).map(Int64.init)
            }
        }.value
    }

    // MARK: - 引用健康

    /// 引用条目在卡片显示时检查原文件（PRD-02 §10）。状态变化后数据库会更新，卡片随之刷新。
    func checkHealthIfNeeded(of item: Item) async {
        guard item.storage == .reference else { return }
        let library = library
        await Task.detached {
            _ = try? library.checkHealth(of: item)
        }.value
    }

    // MARK: - 原始纯文本（CB-22、CB-27、U-05）

    /// 按稳定的条目 UUID 读取保存的全部原始纯文本（按 `itemIndex` 合并多段，保留预格式化空白与超长正文；
    /// 避免 SQLite 复用已删除的整数 rowID 导致读到其他条目的正文）。
    nonisolated static func loadPlainText(for item: Item, in database: AppDatabase) -> String {
        guard let result = try? database.itemAndRepresentations(id: item.id) else {
            return item.searchText
        }
        let representations = result.representations
        if !representations.isEmpty {
            var groups: [(index: Int, reps: [Representation])] = []
            for rep in representations {
                if let last = groups.last, last.index == rep.itemIndex {
                    groups[groups.count - 1].reps.append(rep)
                } else {
                    groups.append((rep.itemIndex, [rep]))
                }
            }
            let segments = groups.compactMap { extractPlainText(from: $0.reps) }
            if !segments.isEmpty {
                return segments.joined(separator: "\n")
            }
        }
        return result.item.searchText
    }

    /// 支持提取为纯文本的剪贴板表示类型，供多段文字判断与正文读取保持同一口径。
    nonisolated static let extractableTextTypes: Set<String> = [
        UTType.utf8PlainText.identifier,
        UTType.plainText.identifier,
        UTType.utf16PlainText.identifier,
        UTType.utf16ExternalPlainText.identifier,
        UTType.url.identifier,
        UTType.rtf.identifier,
        UTType.flatRTFD.identifier,
        UTType.html.identifier,
    ]

    /// 异步只读元数据判断条目是否包含多个可提取的文字段（不读取 data 列，也不把图片等非文字段计入）。
    func hasMultipleTextSegments(for item: Item) async -> Bool {
        let database = database
        let id = item.id
        return await Task.detached(priority: .userInitiated) {
            Self.extractableTextSegmentCount(ofItemID: id, in: database) > 1
        }.value
    }

    nonisolated static func extractableTextSegmentCount(ofItemID id: Item.ID, in database: AppDatabase) -> Int {
        guard let types = try? database.representationTypes(ofItemID: id) else { return 0 }
        return Set(types.filter { extractableTextTypes.contains($0.type) }.map(\.itemIndex)).count
    }

    private nonisolated static func extractPlainText(from representations: [Representation]) -> String? {
        if let utf8 = representations.first(where: { $0.type == UTType.utf8PlainText.identifier }) {
            return String(decoding: utf8.data, as: UTF8.self)
        }
        if let utf16 = representations.first(where: { $0.type == UTType.utf16PlainText.identifier }),
            let text = Representation.decodeUTF16(utf16.data, external: false)
        {
            return text
        }
        if let utf16External = representations.first(where: { $0.type == UTType.utf16ExternalPlainText.identifier }),
            let text = Representation.decodeUTF16(utf16External.data, external: true)
        {
            return text
        }
        if let plain = representations.first(where: { $0.type == UTType.plainText.identifier }),
            let text = Representation.decodePlainText(plain.data)
        {
            return text
        }
        if let url = representations.first(where: { $0.type == UTType.url.identifier }),
            let text = Representation.decodeNonFileURL(url.data)
        {
            return text
        }
        if let rtf = representations.first(where: { $0.type == UTType.rtf.identifier }),
            let attributed = NSAttributedString(rtf: rtf.data, documentAttributes: nil)
        {
            return attributed.string
        }
        // CB-27：只有 RTFD 的一段同样计入多段文字，查看和「复制」用同一份正文；附件的占位符不算文字，
        // 只有附件时继续尝试同一项的 HTML。
        if let rtfd = representations.first(where: { $0.type == UTType.flatRTFD.identifier }),
            let text = NSAttributedString(rtfd: rtfd.data, documentAttributes: nil)?.string
                .replacing("\u{FFFC}", with: ""),
            !text.allSatisfy(\.isWhitespace)
        {
            return text
        }
        if let html = representations.first(where: { $0.type == UTType.html.identifier }),
            let text = HTMLText.rawPlainText(from: html.data)
        {
            return text
        }
        return nil
    }

    func plainText(for item: Item) async -> String {
        let database = database
        return await Task.detached(priority: .userInitiated) {
            Self.loadPlainText(for: item, in: database)
        }.value
    }

    func plainTextSync(for item: Item) -> String {
        Self.loadPlainText(for: item, in: database)
    }

    // MARK: - 代码（CB-27）

    /// 大预览中代码的着色结果，不是代码时为 nil。在后台判断和着色，按条目缓存，来回切换卡片时不重复计算。
    func code(for item: Item, text: String? = nil, limit: Int) async -> AttributedString? {
        guard !Task.isCancelled, acceptsContent else { return nil }
        let generation = contentGeneration
        let key = "\(item.id)-\(item.contentHash ?? "")-\(item.category ?? "")-\(limit)" as NSString
        if let cached = codes.object(forKey: key) {
            return cached.value
        }
        let code = await Self.highlight(text ?? item.searchText, category: item.category, limit: limit)
        guard !Task.isCancelled, acceptsContent, generation == contentGeneration else { return nil }
        codes.setObject(CachedOptionalAttributedString(code), forKey: key)
        return code
    }

    @concurrent
    private static func highlight(_ text: String, category: String?, limit: Int) async -> AttributedString? {
        CodeHighlighting.highlighted(text, category: category, limit: limit)
    }

    // MARK: - 富文本的原格式（CB-27、D-105）

    /// 更大的 HTML 不排版，只显示纯文本：系统的 tidy 解析不能中途取消。
    nonisolated static let maximumHTMLByteCount = 4 * 1_024 * 1_024
    /// 富文本中图片的最长边（px）。一篇文档中的图片合计不超过大预览的预算（D-95）。
    nonisolated static let richImagePixelSize = 2_048

    /// 查看窗口按原格式显示富文本：依次使用 RTFD、RTF、HTML；多段文字、没有这些格式或解析失败时返回 nil，显示纯文本。
    func richDocument(for item: Item, limit: Int) async -> NSAttributedString? {
        guard !Task.isCancelled, acceptsContent else { return nil }
        let generation = contentGeneration
        let key = "\(item.id)-\(item.contentHash ?? "")-\(limit)" as NSString
        if let cached = richDocuments.object(forKey: key) {
            return cached
        }
        guard let (document, hasImages) = await Self.loadRichDocument(for: item, in: database, limit: limit) else {
            return nil
        }
        guard !Task.isCancelled, acceptsContent, generation == contentGeneration else { return nil }
        // 解码后的图片不计入缓存预算，带图片的文档回看时重新生成。
        if !hasImages { richDocuments.setObject(document, forKey: key) }
        return document
    }

    @concurrent
    private static func loadRichDocument(
        for item: Item, in database: AppDatabase, limit: Int
    ) async -> (NSAttributedString, Bool)? {
        guard let result = try? database.itemAndRepresentations(id: item.id),
            Set(result.representations.filter { extractableTextTypes.contains($0.type) }.map(\.itemIndex)).count <= 1
        else { return nil }
        let representations = result.representations
        func data(of type: UTType) -> Data? {
            representations.first { $0.type == type.identifier }?.data
        }
        let text: NSMutableAttributedString
        if let rtfd = data(of: .flatRTFD), let document = RichTextDocument.rtf(rtfd, isRTFD: true, limit: limit) {
            text = document
        } else if let rtf = data(of: .rtf), let document = RichTextDocument.rtf(rtf, isRTFD: false, limit: limit) {
            text = document
        } else if let html = data(of: .html), html.count <= maximumHTMLByteCount,
            let document = HTMLRichText.document(from: html, limit: limit)
        {
            // HTML 中的图片不加载（D-13），排版时已换成图标。
            return Task.isCancelled ? nil : (RichTextDocument.html(document), false)
        } else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let hasImages = await embedImages(in: text)
        guard !Task.isCancelled else { return nil }
        return (text, hasImages)
    }

    /// RTFD 中的图片用大预览的解码器降采样（D-98）；超出预算的图片和其他文件只显示图标。
    private nonisolated static func embedImages(in text: NSMutableAttributedString) async -> Bool {
        var remainingBytes = largePreviewBudget
        var hasImages = false
        for attachment in RichTextDocument.attachments(in: text) {
            guard !Task.isCancelled else { break }
            var decoded: (CGImage, CGSize)?
            if remainingBytes > 0, let data = attachment.data {
                decoded = await PreviewImageDecoder.largePreviews.image(
                    from: data, maximumPixelSize: richImagePixelSize)
            }
            if let (image, size) = decoded, image.bytesPerRow * image.height <= remainingBytes {
                remainingBytes -= image.bytesPerRow * image.height
                hasImages = true
                RichTextDocument.replaceAttachment(
                    at: attachment.range, in: text, image: image, naturalSize: size, placeholder: .photo)
            } else {
                let placeholder: RichTextDocument.Placeholder =
                    attachment.isFolder
                    ? .folder : decoded != nil || RichTextDocument.isImage(attachment.data) ? .photo : .doc
                RichTextDocument.replaceAttachment(
                    at: attachment.range, in: text, image: nil, naturalSize: .zero, placeholder: placeholder)
            }
        }
        return hasImages
    }

    // MARK: - 富文本

    /// 富文本保留基本样式（SH-20）：粗体、斜体、下划线、删除线。字号统一，颜色跟随系统外观，
    /// 否则深色模式下黑色的文字看不清。没有 RTF 时返回 nil，显示纯文本。
    /// 卡片里只显示几行，默认只取前 2,000 个字。查看窗口按原格式显示，见 `richDocument(for:limit:)`。
    func richText(for item: Item, size: CGFloat = textSize, limit: Int = 2_000) async -> AttributedString? {
        guard !Task.isCancelled, acceptsContent else { return nil }
        let generation = contentGeneration
        let key = "\(item.id)-\(item.contentHash ?? "")-\(size)-\(limit)" as NSString
        if let cached = richTexts.object(forKey: key) {
            return cached.value
        }
        guard let text = await Self.loadRichText(for: item, in: database, size: size, limit: limit) else { return nil }
        guard !Task.isCancelled, acceptsContent, generation == contentGeneration else { return nil }
        richTexts.setObject(CachedAttributedString(text), forKey: key)
        return text
    }

    @concurrent
    private static func loadRichText(
        for item: Item, in database: AppDatabase, size: CGFloat, limit: Int
    ) async -> AttributedString? {
        // 按稳定 UUID 读取表示；多段文字条目包含多个可提取文字的 itemIndex，交由纯文本合并视图展示全部段落。
        guard let result = try? database.itemAndRepresentations(id: item.id),
            Set(result.representations.filter { extractableTextTypes.contains($0.type) }.map(\.itemIndex)).count <= 1,
            let data = result.representations.first(where: { $0.type == UTType.rtf.identifier })?.data,
            let source = NSAttributedString(rtf: data, documentAttributes: nil)
        else { return nil }
        // 按 Swift 字符（字形簇）边界截断，与页脚字数统计和截断提示保持同一计数单位，避免 emoji 等代理对提前截断。
        let string = source.string
        let endIndex = string.index(string.startIndex, offsetBy: limit, limitedBy: string.endIndex) ?? string.endIndex
        let utf16Length = string[..<endIndex].utf16.count
        let range = NSRange(location: 0, length: min(utf16Length, source.length))
        let output = NSMutableAttributedString(string: source.attributedSubstring(from: range).string)
        source.enumerateAttributes(in: range) { attributes, range, _ in
            let traits = (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
            var font = NSFont.systemFont(ofSize: size, weight: traits.contains(.bold) ? .semibold : .regular)
            if traits.contains(.italic) {
                font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? font
            }
            output.addAttribute(.font, value: font, range: range)
            for key in [NSAttributedString.Key.underlineStyle, .strikethroughStyle] {
                if let value = attributes[key] {
                    output.addAttribute(key, value: value, range: range)
                }
            }
        }
        return try? AttributedString(output, including: \.appKit)
    }
}

/// SH-12、D-95：ImageIO 读取和降采样，Core Image 输出限额位图并显式释放中间缓存。
/// 避开 ImageIO 缩略图缩放路径中观测到的 CoreGraphics 栅格内存持续增长。
private actor PreviewImageDecoder {
    static let thumbnails = PreviewImageDecoder(prioritizesInteraction: false)
    static let largePreviews = PreviewImageDecoder(prioritizesInteraction: true)
    private let prioritizesInteraction: Bool
    private lazy var context = CIContext(
        options: [.cacheIntermediates: false, .priorityRequestLow: !prioritizesInteraction])

    private init(prioritizesInteraction: Bool) {
        self.prioritizesInteraction = prioritizesInteraction
    }

    func thumbnail(
        for item: Item, in database: AppDatabase, fileURL: URL?, maximumPixelSize: Int
    ) -> (CGImage, CGSize?)? {
        guard !Task.isCancelled else { return nil }
        let result = autoreleasepool {
            decode(for: item, in: database, fileURL: fileURL, maximumPixelSize: maximumPixelSize)
        }
        context.clearCaches()
        return result
    }

    /// CB-27、D-105：富文本中的图片。返回降采样后的图片和原图按分辨率换算的显示尺寸（pt）。
    func image(from data: Data, maximumPixelSize: Int) -> (CGImage, CGSize)? {
        guard !Task.isCancelled else { return nil }
        let result = autoreleasepool { () -> (CGImage, CGSize)? in
            guard
                let source = CGImageSourceCreateWithData(
                    data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                let (image, pixelSize) = decode(source, maximumPixelSize: maximumPixelSize), let pixelSize
            else { return nil }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let dpi = (properties?[kCGImagePropertyDPIWidth] as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 72
            let orientation = properties?[kCGImagePropertyOrientation] as? Int32 ?? 1
            let size = CGSize(width: pixelSize.width * 72 / dpi, height: pixelSize.height * 72 / dpi)
            // EXIF 方向 5–8 旋转了 90°，解码后的图片宽高互换。
            return (image, orientation >= 5 ? CGSize(width: size.height, height: size.width) : size)
        }
        context.clearCaches()
        return result
    }

    private func decode(
        for item: Item, in database: AppDatabase, fileURL: URL?, maximumPixelSize: Int
    ) -> (CGImage, CGSize?)? {
        guard !Task.isCancelled else { return nil }
        let source: CGImageSource?
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let fileURL {
            // D-11：只在进程内读取原图，不把库路径交给系统预览或其他 App。
            source = CGImageSourceCreateWithURL(fileURL as CFURL, options)
        } else if let data = try? database.firstRepresentationData(
            of: item.id,
            matchingType: {
                UTType($0)?.conforms(to: .image) == true
            })
        {
            source = CGImageSourceCreateWithData(data as CFData, options)
        } else {
            return nil
        }
        guard let source else { return nil }
        return decode(source, maximumPixelSize: maximumPixelSize)
    }

    private func decode(_ source: CGImageSource, maximumPixelSize: Int) -> (CGImage, CGSize?)? {
        guard !Task.isCancelled else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int
        let height = properties?[kCGImagePropertyPixelHeight] as? Int
        let depth = properties?[kCGImagePropertyDepth] as? Int ?? 8
        var pixelLimit = maximumPixelSize
        if maximumPixelSize > PreviewLoader.thumbnailPixelSize, let width, let height, width > 0, height > 0 {
            let pixelBudget: Double = depth > 8 ? 3_500_000 : 7_000_000
            let scale = min(1, sqrt(pixelBudget / (Double(width) * Double(height))))
            pixelLimit = min(pixelLimit, max(1, Int(Double(max(width, height)) * scale)))
        }
        // 先用格式自身的 2/4/8 倍降采样减少解码工作；不支持的格式由 Core Image 按输出尺寸渲染。
        let longestEdge = max(width ?? 0, height ?? 0)
        let subsample = [8, 4, 2].first { longestEdge / $0 >= pixelLimit } ?? 1
        guard
            let original = CGImageSourceCreateImageAtIndex(
                source, 0,
                [
                    kCGImageSourceShouldCache: false,
                    kCGImageSourceShouldCacheImmediately: false,
                    kCGImageSourceShouldAllowFloat: false,
                    kCGImageSourceSubsampleFactor: subsample,
                ] as CFDictionary)
        else { return nil }
        let orientation = properties?[kCGImagePropertyOrientation] as? Int32 ?? 1
        let input = CIImage(cgImage: original).oriented(forExifOrientation: orientation)
        let extent = input.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite, !extent.isNull else { return nil }
        let scale = min(1, CGFloat(pixelLimit) / max(extent.width, extent.height))
        let outputRect = CGRect(
            x: 0, y: 0, width: max(1, floor(extent.width * scale)), height: max(1, floor(extent.height * scale)))
        let scaled =
            input
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let colorSpace =
            original.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard !Task.isCancelled,
            let thumbnail = context.createCGImage(
                scaled, from: outputRect, format: depth > 8 ? .RGBA16 : .RGBA8,
                colorSpace: colorSpace, deferred: false)
        else { return nil }
        return (thumbnail, width.flatMap { width in height.map { CGSize(width: width, height: $0) } })
    }
}

/// D-95：小规模、按最近使用顺序逐出的图片缓存。插入完成后持有的解码字节数不超过预算；
/// 可见视图和正在解码的任务另有持有，不把这里的预算表述为整个进程的内存上限。
private final class ImageCache {
    private struct Entry {
        let image: PreviewLoader.Image
        var lastUse: UInt64
    }

    private let byteLimit: Int
    private let countLimit: Int
    private var entries: [String: Entry] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0

    init(byteLimit: Int, countLimit: Int) {
        self.byteLimit = byteLimit
        self.countLimit = countLimit
    }

    var statistics: PreviewLoader.CacheStatistics { .init(bytes: bytes, count: entries.count) }

    func image(for key: String) -> PreviewLoader.Image? {
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.lastUse = clock
        entries[key] = entry
        return entry.image
    }

    func insert(_ image: PreviewLoader.Image, for key: String) {
        if let old = entries.removeValue(forKey: key) { bytes -= old.image.decodedByteCount }
        let cost = image.decodedByteCount
        guard cost > 0, cost <= byteLimit else { return }
        while bytes > byteLimit - cost || entries.count >= countLimit {
            guard let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) else { break }
            bytes -= oldest.value.image.decodedByteCount
            entries.removeValue(forKey: oldest.key)
        }
        clock &+= 1
        entries[key] = Entry(image: image, lastUse: clock)
        bytes += cost
    }

    func removeAll() {
        entries.removeAll()
        bytes = 0
    }
}

/// `NSCache` 只能保存类的实例；使用具体的非泛型 `nonisolated` 类，避免默认 MainActor 隔离下泛型 `deinit` 在 macOS 14 Release 全模块优化中触发编译器崩溃。
private nonisolated final class CachedAttributedString {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

private nonisolated final class CachedOptionalAttributedString {
    let value: AttributedString?
    init(_ value: AttributedString?) { self.value = value }
}
