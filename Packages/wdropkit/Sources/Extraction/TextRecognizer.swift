import Foundation
import ImageIO
import Vision

/// 图片文字识别（SE-07）：Vision 在本机运行，不联网。识别出的文字只用于搜索，与分类无关。
public enum TextRecognizer {
    /// 图片从哪里读取：内容库或引用的文件，或剪贴板中保存的图片数据。
    public enum Source: Sendable {
        case file(URL)
        case data(Data)
    }

    /// 识别用的接口。macOS 26 起沿用 Vision 的 `RecognizeTextRequest`；更早的系统用
    /// `VNRecognizeTextRequest`，设置相同，像素上限、补充识别、去重和字数上限也共用。
    enum Engine: CaseIterable, Sendable {
        case current
        case legacy

        static var preferred: Engine {
            if #available(macOS 26, *) { .current } else { .legacy }
        }
    }

    /// 一次识别的输入：原图（文件或数据），或补充识别用的放大图。
    enum Input: @unchecked Sendable {
        case file(URL)
        case data(Data)
        case image(CGImage)
    }

    /// 中文（简体、繁体）和英文。中文模型同时能识别其中的英文和数字。
    static let languageIdentifiers = ["zh-Hans", "zh-Hant", "en-US"]
    static let languages = languageIdentifiers.map(Locale.Language.init(identifier:))
    /// 超过约 1 亿像素（如 10,000 × 10,000）的图片不识别，避免占用过多内存。
    static let maximumPixels = 100_000_000
    /// SE-07：小截图补做一次 2 倍识别；放大图最多 400 万像素（RGBA 约 16 MB）。
    static let maximumSupplementalPixels = 4_000_000

    /// 识别出的文字，按阅读顺序每行一段，最多 `limit` 个字（和正文摘录一致，PRD-03 §5.2）。
    /// 读不了的图片、太大的图片、没有文字或识别失败时为 nil。
    public static func recognize(_ source: Source, limit: Int = TextExtractor.defaultLimit) async -> String? {
        await recognize(source, limit: limit, engine: .preferred)
    }

    /// 单元测试用同一批图片把两种接口都跑一遍。
    static func recognize(_ source: Source, limit: Int, engine: Engine) async -> String? {
        guard let imageSource = imageSource(of: source),
            let size = dimensions(of: imageSource),
            size.width > 0, size.height > 0,
            let pixels = size.width.multipliedReportingOverflow(by: size.height).overflow
                ? nil : size.width * size.height,
            pixels <= maximumPixels
        else { return nil }
        let lines: [String]
        do {
            switch source {
            case .file(let url): lines = try await recognizeLines(in: .file(url), engine: engine)
            case .data(let data): lines = try await recognizeLines(in: .data(data), engine: engine)
            }
        } catch {
            return nil
        }
        guard !Task.isCancelled,
            let image = autoreleasepool(invoking: {
                supplementalImage(from: imageSource, width: size.width, height: size.height)
            })
        else {
            return searchableText(primary: lines, supplemental: [], limit: limit)
        }
        // SE-07：同一张小字号截图在不同尺寸下可能识别出不同的字，且错误结果也可能置信度为 1。
        // 保留原图的文字，再补充放大图中不同的行；不能用放大结果直接替换原图结果。
        let supplemental = (try? await recognizeLines(in: .image(image), engine: engine)) ?? []
        return searchableText(primary: lines, supplemental: supplemental, limit: limit)
    }

    /// 每个文字区域取最可能的一行。
    private static func recognizeLines(in input: Input, engine: Engine) async throws -> [String] {
        if engine == .current, #available(macOS 15, *) {
            let request = makeRequest()
            let observations: [RecognizedTextObservation] =
                switch input {
                case .file(let url): try await request.perform(on: url)
                case .data(let data): try await request.perform(on: data)
                case .image(let image): try await request.perform(on: image)
                }
            return observations.compactMap { $0.topCandidates(1).first?.string }
        }
        return try await legacyLines(in: input)
    }

    @available(macOS 15, *)
    private static func makeRequest() -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = true
        return request
    }

    /// macOS 26 之前的系统用旧接口。它是同步调用，放在专用的串行队列上执行，不占用 Swift 并发的线程池：
    /// 线程池的线程很少，同步等待 Vision 会让其他任务（包括 Vision 自己的内部任务）排不上，甚至卡死。
    /// 任务取消时中止识别。
    static func legacyLines(in input: Input) async throws -> [String] {
        try Task.checkCancellation()
        let recognition = LegacyRecognition(input)
        let lines = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                legacyQueue.async {
                    continuation.resume(with: Result { try recognition.perform() })
                }
            }
        } onCancel: {
            recognition.cancel()
        }
        try Task.checkCancellation()
        return lines
    }

    private static let legacyQueue = DispatchQueue(label: "wdrop.text-recognition.legacy", qos: .utility)

    /// 一次旧接口的识别。请求只在 `legacyQueue` 上执行；`VNRequest.cancel()` 可以在其他线程调用。
    private final class LegacyRecognition: @unchecked Sendable {
        private let request = VNRecognizeTextRequest()
        private let handler: VNImageRequestHandler

        init(_ input: Input) {
            request.recognitionLevel = .accurate
            request.recognitionLanguages = TextRecognizer.languageIdentifiers
            request.usesLanguageCorrection = true
            handler =
                switch input {
                case .file(let url): VNImageRequestHandler(url: url)
                case .data(let data): VNImageRequestHandler(data: data)
                case .image(let image): VNImageRequestHandler(cgImage: image)
                }
        }

        func perform() throws -> [String] {
            try handler.perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }

        func cancel() { request.cancel() }
    }

    /// 只用于检索，按原图、放大图的顺序去重，仍遵守正文摘录的字数上限（D-50）。
    static func searchableText(primary: [String], supplemental: [String], limit: Int) -> String? {
        var seen = Set(primary)
        let lines = primary + supplemental.filter { seen.insert($0).inserted }
        return TextExtractor.tidy(lines.joined(separator: "\n"), limit: limit)
    }

    /// 只给小图分配放大缓冲区，大图保持原来的单次识别。先查尺寸再解码，避免额外的大图内存峰值。
    static func supplementalImage(of source: Source) -> CGImage? {
        guard let imageSource = imageSource(of: source), let size = dimensions(of: imageSource) else { return nil }
        return supplementalImage(from: imageSource, width: size.width, height: size.height)
    }

    private static func supplementalImage(from imageSource: CGImageSource, width: Int, height: Int) -> CGImage? {
        let pixels = width * height
        guard pixels > 0, pixels <= maximumSupplementalPixels / 4, max(width, height) <= 2_048,
            let original = CGImageSourceCreateThumbnailAtIndex(
                imageSource, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                ] as CFDictionary),
            let context = CGContext(
                data: nil, width: original.width * 2, height: original.height * 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage()
    }

    /// 剪贴板中的同一张图片可能有多种格式，选第一种读得了的。
    public static func isReadable(_ data: Data) -> Bool {
        guard let source = imageSource(of: .data(data)) else { return false }
        return dimensions(of: source) != nil
    }

    /// 只读图片的属性，不解码像素。内容库中的文件没有扩展名，由 ImageIO 按内容判断格式。
    private static func dimensions(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    private static func imageSource(of source: Source) -> CGImageSource? {
        switch source {
        case .file(let url): CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data): CGImageSourceCreateWithData(data as CFData, nil)
        }
    }
}
