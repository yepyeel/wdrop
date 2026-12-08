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

    /// 中文（简体、繁体）和英文。中文模型同时能识别其中的英文和数字。
    static let languages = ["zh-Hans", "zh-Hant", "en-US"].map(Locale.Language.init(identifier:))
    /// 超过约 1 亿像素（如 10,000 × 10,000）的图片不识别，避免占用过多内存。
    static let maximumPixels = 100_000_000
    /// SE-07：小截图补做一次 2 倍识别；放大图最多 400 万像素（RGBA 约 16 MB）。
    static let maximumSupplementalPixels = 4_000_000

    /// 识别出的文字，按阅读顺序每行一段，最多 `limit` 个字（和正文摘录一致，PRD-03 §5.2）。
    /// 读不了的图片、太大的图片、没有文字或识别失败时为 nil。
    public static func recognize(_ source: Source, limit: Int = TextExtractor.defaultLimit) async -> String? {
        guard let pixels = pixelCount(of: source), pixels > 0, pixels <= maximumPixels else { return nil }
        let request = makeRequest()
        let observations: [RecognizedTextObservation]
        do {
            switch source {
            case .file(let url): observations = try await request.perform(on: url)
            case .data(let data): observations = try await request.perform(on: data)
            }
        } catch {
            return nil
        }
        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        guard !Task.isCancelled, let image = supplementalImage(of: source) else {
            return searchableText(primary: lines, supplemental: [], limit: limit)
        }
        // SE-07：同一张小字号截图在不同尺寸下可能识别出不同的字，且错误结果也可能置信度为 1。
        // 保留原图的文字，再补充放大图中不同的行；不能用放大结果直接替换原图结果。
        let supplemental = (try? await makeRequest().perform(on: image)) ?? []
        return searchableText(
            primary: lines, supplemental: supplemental.compactMap { $0.topCandidates(1).first?.string }, limit: limit)
    }

    private static func makeRequest() -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = true
        return request
    }

    /// 只用于检索，按原图、放大图的顺序去重，仍遵守正文摘录的字数上限（D-50）。
    static func searchableText(primary: [String], supplemental: [String], limit: Int) -> String? {
        var seen = Set(primary)
        let lines = primary + supplemental.filter { seen.insert($0).inserted }
        return TextExtractor.tidy(lines.joined(separator: "\n"), limit: limit)
    }

    /// 只给小图分配放大缓冲区，大图保持原来的单次识别。先查尺寸再解码，避免额外的大图内存峰值。
    static func supplementalImage(of source: Source) -> CGImage? {
        guard let pixels = pixelCount(of: source), pixels > 0, pixels <= maximumSupplementalPixels / 4,
            let imageSource = imageSource(of: source),
            let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            max(width, height) <= 2_048,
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
        pixelCount(of: .data(data)) != nil
    }

    /// 只读图片的属性，不解码像素。内容库中的文件没有扩展名，由 ImageIO 按内容判断格式。
    private static func pixelCount(of source: Source) -> Int? {
        guard let image = imageSource(of: source),
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return width * height
    }

    private static func imageSource(of source: Source) -> CGImageSource? {
        switch source {
        case .file(let url): CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data): CGImageSourceCreateWithData(data as CFData, nil)
        }
    }
}
