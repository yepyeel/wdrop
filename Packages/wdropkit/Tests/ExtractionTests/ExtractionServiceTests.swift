import Core
import Foundation
import Storage
import Testing

@testable import Extraction

/// 正文摘录在后台补写到数据库（SE-02）。
final class ExtractionServiceTests {
    private let root: URL
    private let files: URL
    private let library: Library

    init() throws {
        root = URL.temporaryDirectory.appending(path: "wdrop-extraction-service-\(UUID())")
        files = root.appending(path: "Files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        library = Library(
            database: try AppDatabase.inMemory(),
            store: ContentStore(paths: AppPaths(root: root.appending(path: "wdrop"))))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = files.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test func excerptsAreAppendedAfterThePath() async throws {
        let copy = try library.addFiles([try file("纪要.txt", "周五发布会议")], to: .library, as: .copy)
        let reference = try library.addFiles([try file("readme.md", "# 安装说明")], to: .shelf, as: .reference)

        await ExtractionService(library: library).processBacklog()

        for (item, excerpt) in [(copy, "周五发布会议"), (reference, "# 安装说明")] {
            let saved = try #require(try library.database.item(id: item.id))
            #expect(saved.extractedAt != nil)
            #expect(saved.excerpt == excerpt)
            // 第一行仍是文件路径，按路径也能搜到
            #expect(saved.searchText.hasPrefix(item.searchText + "\n"))
        }
        #expect(try library.database.itemsNeedingExtraction(limit: 10).isEmpty)
    }

    /// 堆本身没有内容，其中的文件各自提取。
    @Test func filesInAStackAreExtractedOneByOne() async throws {
        let stack = try library.addFiles(
            [try file("a.txt", "第一份"), try file("b.txt", "第二份")], to: .library, as: .copy)

        await ExtractionService(library: library).processBacklog()

        let children = try library.database.files(in: stack)
        #expect(children.map(\.excerpt) == ["第一份", "第二份"])
        let saved = try #require(try library.database.item(id: stack.id))
        #expect(saved.extractedAt == nil)
        // ST-05：子条目不单独显示，摘录汇总到堆上，按正文能找到整个堆；成员的名称和路径仍在前面
        #expect(saved.searchText.hasSuffix("第一份\n第二份"))
        #expect(saved.searchText.hasPrefix("a.txt\n"))
    }

    /// 找不到原文件或没有文字时只记下提取过，不会一直重试。
    @Test func missingFilesAreMarkedAsExtracted() async throws {
        let url = try file("会被删除.txt", "内容")
        let item = try library.addFiles([url], to: .shelf, as: .reference)
        try FileManager.default.removeItem(at: url)

        await ExtractionService(library: library).processBacklog()

        let saved = try #require(try library.database.item(id: item.id))
        #expect(saved.extractedAt != nil)
        #expect(saved.excerpt == nil)
        #expect(saved.health == .missing)
    }

    /// PRD-02 §12：引用的文件还没有下载到本地时不读取（读取会触发 iCloud 下载），只记下提取过；
    /// 库中的副本不受影响。
    @Test func datalessReferencesAreNotRead() async throws {
        let reference = try library.addFiles([try file("云端.txt", "不应读取")], to: .shelf, as: .reference)
        let copy = try library.addFiles([try file("本地.txt", "照常读取")], to: .library, as: .copy)
        let checked = Paths()

        await ExtractionService(
            library: library,
            isDataless: { url in
                checked.append(url)
                return true
            }
        ).processBacklog()

        let saved = try #require(try library.database.item(id: reference.id))
        #expect(saved.extractedAt != nil)
        #expect(saved.excerpt == nil)
        #expect(try library.database.item(id: copy.id)?.excerpt == "照常读取")
        #expect(checked.values.map(\.lastPathComponent) == ["云端.txt"])
    }

    @Test func ordinaryFilesAreNotDataless() throws {
        #expect(!ContentStore.isDataless(try file("普通.txt", "内容")))
        #expect(!ContentStore.isDataless(files.appending(path: "不存在.txt")))
    }

    private final class Paths: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URL] = []
        var values: [URL] { lock.withLock { stored } }
        func append(_ url: URL) { lock.withLock { stored.append(url) } }
    }

    @Test func relocationRequeuesMissingFilesAndRejectsTheOldExtraction() async throws {
        let url = try file("missing.txt", "old content")
        let item = try library.addFiles([url], to: .shelf, as: .reference)
        try FileManager.default.removeItem(at: url)
        await ExtractionService(library: library).processBacklog()
        let failed = try #require(try library.database.item(id: item.id))

        let replacement = try file("recovered.txt", "Recovered searchable content")
        try library.relocate(item, to: replacement)
        try library.database.saveExtraction(nil, for: item.id, extractedFrom: failed)
        #expect(try library.database.itemsNeedingExtraction(limit: 10).map(\.id) == [item.id])

        await ExtractionService(library: library).processBacklog()
        let saved = try #require(try library.database.item(id: item.id))
        #expect(saved.excerpt == "Recovered searchable content")
        #expect(saved.searchText.hasPrefix(replacement.path(percentEncoded: false) + "\n"))
        #expect(saved.health == .ok)
    }

    @Test func healthRecoveryRequeuesAnEmptyExtractionOnlyOnce() async throws {
        let item = try library.addFiles([try file("volume.txt", "Volume restored")], to: .shelf, as: .reference)
        var offline = item
        offline.health = .unavailable
        _ = try library.database.updateReferenceHealth(offline, checkedFrom: item)
        try library.database.saveExtraction(nil, for: item.id)

        #expect(try library.checkHealth(of: item) == .ok)
        #expect(try library.database.itemsNeedingExtraction(limit: 10).map(\.id) == [item.id])
        await ExtractionService(library: library).processBacklog()
        #expect(try library.database.item(id: item.id)?.excerpt == "Volume restored")
        _ = try library.checkHealth(of: item)
        #expect(try library.database.itemsNeedingExtraction(limit: 10).isEmpty)
    }

    @Test func extractionDoesNotWriteToDeletedItems() throws {
        let item = try library.addFiles([try file("deleted.txt", "Content")], to: .library, as: .copy)
        try library.database.markDeleted([item.id])
        try library.database.saveExtraction("Stale text", for: item.id, extractedFrom: item)
        #expect(try library.database.item(id: item.id)?.extractedAt == nil)
    }

    /// 只写这两列：提取期间条目被移到库中，不能被改回去。
    @Test func savingDoesNotOverwriteOtherChanges() throws {
        let item = try library.addFiles([try file("a.txt", "a")], to: .shelf, as: .copy)
        try library.database.move([item.id], to: .library)

        try library.database.saveExtraction("摘录", for: item.id)
        try library.database.saveExtraction("第二次", for: item.id)

        let saved = try #require(try library.database.item(id: item.id))
        #expect(saved.zone == .library)
        #expect(saved.excerpt == "摘录")
    }

    /// 运行中的服务会处理之后放进来的文件。
    @Test func runPicksUpNewFiles() async throws {
        let service = ExtractionService(library: library)
        let task = Task { await service.run() }
        defer { task.cancel() }
        let item = try library.addFiles([try file("later.txt", "后来放进来的")], to: .shelf, as: .copy)

        for _ in 0..<150 {
            if try library.database.item(id: item.id)?.extractedAt != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try library.database.item(id: item.id)?.excerpt == "后来放进来的")
    }
}
