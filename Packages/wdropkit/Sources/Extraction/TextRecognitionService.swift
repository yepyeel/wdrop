import Core
import Foundation
import Storage
import UniformTypeIdentifiers

/// 图片文字识别的后台补写（SE-07、PRD-03 §7「索引」）：图片放进来时没有可搜索的文字，
/// 在后台识别后写回数据库，全文索引随之更新。只用于搜索，不发送给分类服务。
///
/// 等待识别的条目由数据库查询得出，App 重启后自动继续；一次只识别一张，不和界面抢资源。
/// 找不到原文件、读不了图片或没有文字时只记下识别过。引用的文件还没有下载到本地时不读取（PRD-02 §12）。
public struct TextRecognitionService: Sendable {
    private static let batchSize = 10

    public let library: Library
    /// 文件是否只有占位、还没有下载。测试中替换掉，模拟 iCloud Drive 中未下载的文件。
    let isDataless: @Sendable (URL) -> Bool
    /// 剪贴板中的图片格式能不能读。测试中替换掉，不用真的图片。
    let isReadable: @Sendable (Data) -> Bool
    /// 测试中替换掉，不运行 Vision。
    let recognize: @Sendable (TextRecognizer.Source) async -> String?

    public init(library: Library) {
        self.init(library: library, isDataless: ContentStore.isDataless, isReadable: TextRecognizer.isReadable) {
            await TextRecognizer.recognize($0)
        }
    }

    init(
        library: Library, isDataless: @escaping @Sendable (URL) -> Bool,
        isReadable: @escaping @Sendable (Data) -> Bool = { _ in true },
        recognize: @escaping @Sendable (TextRecognizer.Source) async -> String?
    ) {
        self.library = library
        self.isDataless = isDataless
        self.isReadable = isReadable
        self.recognize = recognize
    }

    /// 一直运行到任务取消：每当有新的图片等待识别，就在后台处理完。
    public func run() async {
        do {
            for try await backlog in library.database.observeRecognitionBacklog() where backlog > 0 {
                await processBacklog()
            }
        } catch {
            // 数据库观察失败时停止，下次启动再补
        }
    }

    /// 处理完所有等待识别的图片。
    @concurrent
    public func processBacklog() async {
        while !Task.isCancelled {
            guard let batch = try? library.database.itemsNeedingRecognition(limit: Self.batchSize), !batch.isEmpty
            else { return }
            for item in batch where !Task.isCancelled {
                // 记下失联状态，之后健康检查发现恢复时才能重新安排识别。
                if item.storage == .reference { _ = try? library.checkHealth(of: item) }
                guard let item = try? library.database.item(id: item.id) else { continue }
                let text = await recognizedText(of: item)
                // 识别到一半被取消时不能记成「没有文字」
                guard !Task.isCancelled else { return }
                do {
                    try library.database.saveRecognition(text, for: item.id, recognizedFrom: item)
                } catch {
                    // 写不进去时停下，避免一直重试同一批
                    return
                }
            }
        }
    }

    private func recognizedText(of item: Item) async -> String? {
        // 暂存、库中的图片文件，以及剪贴板中复制的图片文件
        if item.blobHash != nil || item.bookmark != nil {
            guard let url = library.currentURL(of: item), item.storage != .reference || !isDataless(url) else {
                return nil
            }
            return await recognize(.file(url))
        }
        // 剪贴板中的图片：一次复制多张时，每张是一个 itemIndex（CB-03）。先只读格式元数据，
        // 按组筛选可读的图片后再按需读取单个 BLOB，避免把整条剪贴板的所有富文本与大 TIFF 一起读进内存。
        let candidates: [(itemIndex: Int, positions: [Int])] =
            (try? library.database.withRepresentationSnapshot(of: item.id, inlineByteLimit: 0) { _, metadata, _ in
                var grouped: [Int: [Int]] = [:]
                for meta in metadata where UTType(meta.type)?.conforms(to: .image) == true {
                    grouped[meta.itemIndex, default: []].append(meta.position)
                }
                return grouped.sorted { $0.key < $1.key }.map { (itemIndex: $0.key, positions: $0.value) }
            }) ?? []
        var texts: [String] = []
        for group in candidates {
            let winningData: Data? =
                (try? library.database.withRepresentationSnapshot(of: item.id, inlineByteLimit: 0) { _, _, loadData in
                    for position in group.positions {
                        if let data = try loadData(group.itemIndex, position), isReadable(data) {
                            return data
                        }
                    }
                    return nil
                }) ?? nil
            guard let data = winningData else { continue }
            if let text = await recognize(.data(data)) { texts.append(text) }
            guard !Task.isCancelled else { return nil }
        }
        return texts.isEmpty
            ? nil : TextExtractor.tidy(texts.joined(separator: "\n"), limit: TextExtractor.defaultLimit)
    }
}
