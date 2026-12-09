import AppKit
import Core
import PDFKit
import UniformTypeIdentifiers

/// 文件的正文摘录（PRD-03 §5.2）：供搜索（SE-02）和分类使用。只在本机读取文件，不联网。
///
/// - PDF：前 3 页的文字（PDFKit）；加密或损坏的文档没有摘录。
/// - 文本、代码、Markdown、CSV 等：文件开头的文字。
/// - RTF、Word、OpenDocument：系统文本解析。HTML：只解析本地文档树（`HTMLText`），不加载网页资源。
/// - 其他文件（图片、影音、压缩包、Pages 等）：没有摘录，只用文件名和元数据。
public enum TextExtractor {
    /// 正文摘录最多 4,000 个字符（PRD-03 §5.2、§10）。
    public static let defaultLimit = 4_000
    private static let pdfPageLimit = 3

    public struct Result: Sendable, Equatable {
        public var text: String?
        /// PDF 的总页数（PRD-03 §5.2 的 `page_count`）。
        public var pageCount: Int?

        public init(text: String? = nil, pageCount: Int? = nil) {
            self.text = text
            self.pageCount = pageCount
        }
    }

    /// `type` 是文件原来的类型：内容库中的文件按指纹存放，没有扩展名，要按条目的文件名判断。
    public static func extract(from url: URL, type: UTType?, limit: Int = defaultLimit) -> Result {
        guard let type = type ?? (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType else {
            return Result()
        }
        if type.conforms(to: .pdf) {
            return pdf(url, limit: limit)
        }
        if type.conforms(to: .html) {
            return Result(
                text: (try? Data(contentsOf: url)).flatMap(HTMLText.plainText).flatMap { tidy($0, limit: limit) })
        }
        if let documentType = documentType(for: type) {
            let text = try? NSAttributedString(
                url: url, options: [.documentType: documentType], documentAttributes: nil
            ).string
            return Result(text: text.flatMap { tidy($0, limit: limit) })
        }
        if isPlainText(type) {
            return Result(text: plainText(url, limit: limit))
        }
        return Result()
    }

    /// 文件名的扩展名对应的类型。
    public static func type(forFileName name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }

    // MARK: - 各种格式

    private static func pdf(_ url: URL, limit: Int) -> Result {
        autoreleasepool {
            guard let document = PDFDocument(url: url) else { return Result() }
            let totalPages = document.pageCount
            guard !document.isLocked else { return Result(pageCount: totalPages) }
            var text = ""
            var charCount = 0
            for index in 0..<min(totalPages, pdfPageLimit) {
                if let page = document.page(at: index)?.string {
                    text += page
                    text += "\n"
                    charCount += page.count + 1
                }
                if charCount >= limit { break }
            }
            return Result(text: tidy(text, limit: limit), pageCount: totalPages)
        }
    }

    private static let supportedDocumentTypes: [(UTType, NSAttributedString.DocumentType)] = [
        (UTType.rtfd, .rtfd),
        (UTType.flatRTFD, .rtfd),
        (UTType.rtf, .rtf),
        (UTType("com.microsoft.word.doc"), .docFormat),
        (UTType("org.openxmlformats.wordprocessingml.document"), .officeOpenXML),
        (UTType("com.microsoft.word.wordml"), .wordML),
        (UTType("org.oasis-open.opendocument.text"), .openDocument),
    ].compactMap { type, docType in type.map { ($0, docType) } }

    private static let supportedPlainTextTypes: [UTType] = {
        var types: [UTType] = [
            .plainText, .sourceCode, .script, .json, .xml, .yaml, .commaSeparatedText, .tabSeparatedText, .log,
        ]
        if let markdown = UTType("net.daringfireball.markdown") {
            types.append(markdown)
        }
        return types
    }()

    /// 系统能直接解析的富文本文档。必须指明类型：不指明时系统会自己判断，遇到 HTML 会用到只能在主线程使用的网页解析。
    private static func documentType(for type: UTType) -> NSAttributedString.DocumentType? {
        supportedDocumentTypes.first { type.conforms(to: $0.0) }?.1
    }

    private static func isPlainText(_ type: UTType) -> Bool {
        supportedPlainTextTypes.contains { type.conforms(to: $0) }
    }

    /// 只读文件开头：日志等文本文件可能很大。UTF-8 每个字最多 4 个字节，多读一些保证够 `limit` 个字。
    private static func plainText(_ url: URL, limit: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit * 4), !data.isEmpty else { return nil }
        return decode(data).flatMap { tidy($0, limit: limit) }
    }

    private static func decode(_ data: Data) -> String? {
        // 截断时可能切开最后一个字，去掉末尾最多 3 个字节再试
        for trim in 0...min(3, data.count - 1) {
            if let text = String(data: data.dropLast(trim), encoding: .utf8) { return text }
        }
        // GBK 等其他编码
        var text: NSString?
        NSString.stringEncoding(
            for: data, encodingOptions: [.allowLossyKey: false], convertedString: &text, usedLossyConversion: nil)
        return text as String?
    }

    /// 合并多余的空白，最多保留 `limit` 个字；没有文字时返回 nil。
    static func tidy(_ text: String, limit: Int) -> String? {
        var result = ""
        var count = 0
        var pendingSpace: Character?
        for character in text {
            if character.isWhitespace {
                // 换行优先于空格，连续的空白只留一个
                if character.isNewline || pendingSpace == nil { pendingSpace = character.isNewline ? "\n" : " " }
                continue
            }
            if let space = pendingSpace, count > 0 {
                // 空白和后面的字一起放得下才加，不以空白结尾
                if count + 2 > limit { break }
                result.append(space)
                count += 1
            }
            pendingSpace = nil
            result.append(character)
            count += 1
            if count >= limit { break }
        }
        return result.isEmpty ? nil : result
    }
}
