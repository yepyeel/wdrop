import Core
import Foundation
import UniformTypeIdentifiers

/// 发送给分类服务的内容（PRD-03 §5.2）：只包含分类所需的信息，不上传原文件，也不发送文件所在的文件夹。
public struct ClassificationState: Encodable, Sendable, Equatable {
    public var name: String
    public var kind: String
    public var uti: String?
    public var sizeBytes: Int64?
    public var sourceApp: String?
    public var sourceURL: String?
    public var pageCount: Int?
    public var textExcerpt: String?

    enum CodingKeys: String, CodingKey {
        case name, kind, uti
        case sizeBytes = "size_bytes"
        case sourceApp = "source_app"
        case sourceURL = "source_url"
        case pageCount = "page_count"
        case textExcerpt = "text_excerpt"
    }

    public init(
        name: String, kind: String, uti: String? = nil, sizeBytes: Int64? = nil, sourceApp: String? = nil,
        sourceURL: String? = nil, pageCount: Int? = nil, textExcerpt: String? = nil
    ) {
        self.name = name
        self.kind = kind
        self.uti = uti
        self.sizeBytes = sizeBytes
        self.sourceApp = sourceApp
        self.sourceURL = sourceURL
        self.pageCount = pageCount
        self.textExcerpt = textExcerpt
    }

    /// 正文摘录最多 `excerptLength` 个字：文字是文字本身，文件是后台提取的摘录（SE-02），链接是网址。
    public init(item: Item, excerptLength: Int, pageCount: Int? = nil) {
        let ext = (item.title as NSString).pathExtension
        self.init(
            name: item.title,
            kind: item.kind.rawValue,
            uti: item.isFile && !ext.isEmpty ? UTType(filenameExtension: ext)?.identifier : nil,
            sizeBytes: item.byteSize,
            sourceApp: item.sourceAppName,
            sourceURL: item.sourceURL?.absoluteString,
            pageCount: pageCount,
            textExcerpt: item.excerpt.map { String($0.prefix(excerptLength)) })
    }

    /// 超出上下文长度时缩短正文摘录（PRD-03 §5.5）。
    func shortened() -> ClassificationState {
        var state = self
        state.textExcerpt = textExcerpt.map { String($0.prefix(max($0.count / 4, 200))) }
        return state
    }
}
