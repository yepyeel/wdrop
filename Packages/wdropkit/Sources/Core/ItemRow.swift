import Foundation
import GRDB

/// 底部栏和管理窗口中的预览记录（SH-20、MW-01、CB-35）。
///
/// 一次要列出几千条，条目的全文只取开头一段（`searchText` 被截短），执行操作前要按 `id` 重新读取完整的条目。
public struct ItemRow: Equatable, Identifiable, Sendable {
    public var item: Item
    /// 文件为文件大小（引用为原文件的大小）；剪贴板内容为保存的各种格式的大小之和（CB-32）。
    public var size: Int64
    /// SH-20：`item.searchText` 只包含预览，搜索高亮和字数可能需要读取原文。
    public var isTextTruncated: Bool
    public var id: Item.ID { item.id }

    public init(item: Item, size: Int64, isTextTruncated: Bool = false) {
        self.item = item
        self.size = size
        self.isTextTruncated = isTextTruncated
    }

    /// 列表预览最多保留这么多 Unicode 标量；截断时只留下完整字符。
    public static let textLength = 1_000

    /// SH-20、MW-01：直接在查询中截取文本，避免把所有完整文字读入内存。
    /// 从当前表结构取得其余列，新增字段时也保留完整的条目元数据。
    public static func selection(in db: Database, size sizeExpression: String = displaySize) throws -> String {
        let columns = try db.columns(in: Item.databaseTableName)
            .filter { $0.name != "searchText" }
            .map { "item.\"\($0.name.replacingOccurrences(of: "\"", with: "\"\""))\"" }
            .joined(separator: ", ")
        return """
            substr(item.searchText, 1, \(textLength + 1)) AS searchText,
            \(sizeExpression) AS rowSize,
            \(columns)
            """
    }

    /// 列表中显示的大小，见 `size`。使用物化的 `itemRepSize` 表，避免遍历大容量 `representation` BLOB 页。
    public static let displaySize = """
        COALESCE(item.byteSize, (SELECT totalBytes FROM itemRepSize WHERE itemRowID = item.rowID), 0)
        """

    /// ST-53：条目在 wdrop 中实际占用的空间：内容库中的文件（副本、剪切，堆中的文件也算）加上保存的剪贴板格式。
    /// 引用只记位置，不占空间。同一份内容被多个条目使用时，每个条目各算一次。
    public static let storedSize = """
        (CASE WHEN item.blobHash IS NOT NULL THEN COALESCE(item.byteSize, 0) ELSE 0 END)
        + (SELECT COALESCE(SUM(child.byteSize), 0) FROM item child
            WHERE child.parentRowID = item.rowID AND child.blobHash IS NOT NULL)
        + COALESCE((SELECT totalBytes FROM itemRepSize WHERE itemRowID = item.rowID), 0)
        """

    public init(row: Row) throws {
        var item = try Item(row: row)
        let isTextTruncated = item.searchText.unicodeScalars.count > Self.textLength
        if isTextTruncated {
            // SH-20：查询多取一个标量。最后一个字符可能跨过边界，去掉整组可保留完整的前缀。
            item.searchText = String(item.searchText.dropLast())
        }
        self.init(item: item, size: row["rowSize"], isTextTruncated: isTextTruncated)
    }
}
