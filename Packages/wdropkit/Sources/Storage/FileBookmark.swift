import Foundation

/// 引用条目的文件书签（PRD-02 §2.2）：同一磁盘内文件被移动、改名后仍能找到。
///
/// 不开沙盒（D-16），所以用普通书签，不需要安全作用域。
public enum FileBookmark {
    public static func make(for url: URL) throws -> Data {
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// 解析书签，得到文件现在的位置。文件被删除或所在磁盘未连接时抛出错误。
    /// `isStale` 为 true 时文件已经移动，调用方应保存新的书签。
    public static func resolve(_ bookmark: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
            bookmarkDataIsStale: &isStale)
        return (url, isStale)
    }
}
