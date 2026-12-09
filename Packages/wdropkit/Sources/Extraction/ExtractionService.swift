import Core
import Foundation
import Storage

/// 正文摘录的后台补写（SE-02、PRD-03 §7「索引」）：文件放进来时只记下文件名和路径，
/// 正文在后台读取，写回数据库后全文索引随之更新，搜索和分类都能用上。
///
/// 等待提取的条目由数据库查询得出，App 重启后自动继续；找不到原文件或没有可提取的文字时只记下提取过。
/// 引用的文件还没有下载到本地（如 iCloud Drive）时不读取，同样只记下提取过：引用不触发下载（PRD-02 §12）。
public struct ExtractionService: Sendable {
    private static let batchSize = 20

    public let library: Library
    public let limit: Int
    /// 文件是否只有占位、还没有下载。测试中替换掉，模拟 iCloud Drive 中未下载的文件。
    let isDataless: @Sendable (URL) -> Bool

    public init(library: Library, limit: Int = TextExtractor.defaultLimit) {
        self.init(library: library, limit: limit, isDataless: ContentStore.isDataless)
    }

    init(library: Library, limit: Int = TextExtractor.defaultLimit, isDataless: @escaping @Sendable (URL) -> Bool) {
        self.library = library
        self.limit = limit
        self.isDataless = isDataless
    }

    /// 一直运行到任务取消：每当有新的文件等待提取，就在后台处理完。
    public func run() async {
        do {
            for try await backlog in library.database.observeExtractionBacklog() where backlog > 0 {
                await processBacklog()
            }
        } catch {
            // 数据库观察失败时停止，下次启动再补
        }
    }

    /// 处理完所有等待提取的条目。读取文件内容的工作在后台线程进行。
    @concurrent
    public func processBacklog() async {
        while !Task.isCancelled {
            guard let batch = try? library.database.itemsNeedingExtraction(limit: Self.batchSize), !batch.isEmpty
            else { return }
            for item in batch where !Task.isCancelled {
                // SE-02：记下失联状态，之后健康检查发现恢复时才能重新安排提取。
                if item.storage == .reference { _ = try? library.checkHealth(of: item) }
                guard let item = try? library.database.item(id: item.id) else { continue }
                let text = autoreleasepool {
                    library.currentURL(of: item).flatMap { url -> String? in
                        // PRD-02 §12：引用不触发下载，没有下载的文件只用文件名和元数据
                        guard item.storage != .reference || !isDataless(url) else { return nil }
                        return TextExtractor.extract(
                            from: url, type: TextExtractor.type(forFileName: item.title), limit: limit
                        ).text
                    }
                }
                do {
                    try library.database.saveExtraction(text, for: item.id, extractedFrom: item)
                } catch {
                    // 写不进去时停下，避免一直重试同一批
                    return
                }
            }
        }
    }
}
