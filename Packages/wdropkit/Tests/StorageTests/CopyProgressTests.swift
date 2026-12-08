import Core
import Foundation
import GRDB
import Testing

@testable import Storage

/// ST-52：复制大文件时的进度和取消。取消后库中不留下内容，用户的文件保持原样（PRD-02 §9）。
struct CopyProgressTests {
    private final class Fixture {
        static let size = 8 << 20

        let root: URL
        let files: URL
        let trash: URL
        let database: AppDatabase
        var store: ContentStore
        var library: Library { Library(database: database, store: store) }

        init() throws {
            root = URL.temporaryDirectory.appending(path: "wdrop-progress-\(UUID())").resolvingSymlinksInPath()
            files = root.appending(path: "Files")
            trash = root.appending(path: "Trash")
            for directory in [files, trash] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            database = try AppDatabase.inMemory()
            store = ContentStore(paths: AppPaths(root: root.appending(path: "wdrop")))
            // 逐块复制才有中途的进度，可以在复制到一半时取消
            store.allowsCloning = false
            let trash = trash
            store.moveToTrash = { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: UUID().uuidString))
            }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// 大小为 `bytes` 的文件，每个文件的内容都不同。
        func file(_ name: String, bytes: Int = size) throws -> URL {
            let url = files.appending(path: name)
            var data = Data(count: bytes)
            data.replaceSubrange(0..<min(name.utf8.count, bytes), with: Data(name.utf8.prefix(bytes)))
            try data.write(to: url)
            return url
        }

        /// 内容库中的内容数，不算暂存目录和保护标记。
        var storedCount: Int {
            let manager = FileManager.default
            let prefixes =
                (try? manager.contentsOfDirectory(at: store.paths.blobs, includingPropertiesForKeys: nil)) ?? []
            return prefixes.filter { $0.lastPathComponent.count == 2 }
                .map { (try? manager.contentsOfDirectory(atPath: $0.path)) ?? [] }
                .reduce(0) { $0 + $1.count }
        }

        var stagingIsEmpty: Bool {
            ((try? FileManager.default.contentsOfDirectory(atPath: store.stagingDirectory.path)) ?? []).isEmpty
        }

        var trashIsEmpty: Bool {
            ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).isEmpty
        }
    }

    /// 进度推进到 `fraction` 时取消，模拟用户在复制或校验的中途点「取消」。
    private func cancel(_ progress: Progress, at fraction: Double) -> NSKeyValueObservation {
        progress.observe(\.fractionCompleted) { progress, _ in
            if progress.fractionCompleted >= fraction { progress.cancel() }
        }
    }

    private func size(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int
    }

    // MARK: - 复制

    /// 克隆时中途没有进度，完成时也要补满。
    @Test(arguments: [false, true])
    func importReportsEveryByte(allowsCloning: Bool) throws {
        let f = try Fixture()
        f.store.allowsCloning = allowsCloning
        let progress = Progress()

        let stored = try f.store.importCopy(of: try f.file("a.bin"), progress: progress)

        #expect(stored.byteSize == Int64(Fixture.size))
        #expect(progress.totalUnitCount == Int64(Fixture.size) * 2)
        #expect(progress.completedUnitCount == progress.totalUnitCount)
    }

    /// 0.2 在复制中，0.7 在计算指纹中。
    @Test(arguments: [0.2, 0.7])
    func cancellingAnImportLeavesNothingBehind(at fraction: Double) throws {
        let f = try Fixture()
        let source = try f.file("a.bin")
        let progress = Progress()
        let observation = cancel(progress, at: fraction)

        #expect(throws: CancellationError.self) { try f.store.importCopy(of: source, progress: progress) }

        withExtendedLifetime(observation) {}
        #expect(size(source) == Fixture.size)
        #expect(f.storedCount == 0)
        #expect(f.stagingIsEmpty)
    }

    @Test func cancelledBeforeStartingCopiesNothing() throws {
        let f = try Fixture()
        let progress = Progress()
        progress.cancel()

        #expect(throws: CancellationError.self) { try f.store.importCopy(of: try f.file("a.bin"), progress: progress) }
        #expect(f.storedCount == 0)
        #expect(f.stagingIsEmpty)
    }

    // MARK: - 剪切

    /// 跨磁盘剪切：0.2 在复制中，0.5 在计算拷贝的指纹，0.8 在校验原文件。原文件都还没移到废纸篓。
    @Test(arguments: [0.2, 0.5, 0.8])
    func cancellingACrossDiskCutKeepsTheOriginal(at fraction: Double) throws {
        let f = try Fixture()
        f.store.isOnLibraryVolume = { _, _ in false }
        let source = try f.file("a.bin")
        let progress = Progress()
        let observation = cancel(progress, at: fraction)

        #expect(throws: CancellationError.self) { try f.store.prepareMove(of: source, progress: progress) }

        withExtendedLifetime(observation) {}
        #expect(size(source) == Fixture.size)
        #expect(f.trashIsEmpty)
        #expect(f.storedCount == 0)
        #expect(f.stagingIsEmpty)
    }

    /// 同一磁盘剪切先把原文件移进来再计算指纹：取消时放回原处。
    @Test func cancellingASameDiskCutPutsTheFileBack() throws {
        let f = try Fixture()
        let source = try f.file("a.bin")
        let progress = Progress()
        let observation = cancel(progress, at: 0.4)

        #expect(throws: CancellationError.self) { try f.store.prepareMove(of: source, progress: progress) }

        withExtendedLifetime(observation) {}
        #expect(size(source) == Fixture.size)
        #expect(f.storedCount == 0)
        #expect(f.stagingIsEmpty)
    }

    // MARK: - 导出和放回

    @Test func cancellingAnExportRemovesThePartialFile() throws {
        let f = try Fixture()
        let stored = try f.store.importCopy(of: try f.file("a.bin"))
        let destination = f.root.appending(path: "Export")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let progress = Progress()
        let observation = cancel(progress, at: 0.3)

        #expect(throws: CancellationError.self) {
            try f.store.export(stored.hash, named: "a.bin", to: destination, progress: progress)
        }

        withExtendedLifetime(observation) {}
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        #expect(f.store.contains(stored.hash))
    }

    @Test func cancellingAPutBackLeavesTheOriginalLocationEmpty() throws {
        let f = try Fixture()
        let source = try f.file("a.bin")
        let item = try f.library.addFiles([source], to: .library, as: .moved)
        let progress = Progress()
        let observation = cancel(progress, at: 0.3)

        #expect(throws: CancellationError.self) { try f.library.putBack(item, progress: progress) }

        withExtendedLifetime(observation) {}
        // 临时拷贝也删掉了，原目录中什么都没有；条目还在库中，可以再试
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.files.path).isEmpty)
        #expect(try f.database.item(id: item.id)?.zone == .library)
        #expect(f.storedCount == 1)
    }

    // MARK: - 一次多个文件

    /// JV-20、SE-02：复制/剪切进行期间的手动分类、正文提取和删除状态必须保留。
    @Test(arguments: ["copy", "pin", "move"], [false, true])
    func conversionPreservesConcurrentMetadata(operation: String, isStack: Bool) throws {
        let f = try Fixture()
        f.store.isOnLibraryVolume = { _, _ in false }
        let sources = try isStack ? [f.file("a.bin"), f.file("b.bin")] : [f.file("a.bin")]
        let item = try f.library.addFiles(sources, to: .shelf, as: .reference)
        let fileIDs = try f.library.files(in: item).map(\.id)
        let database = f.database
        let progress = Progress()
        let observation = progress.observe(\.fractionCompleted) { progress, _ in
            guard progress.fractionCompleted >= 0.2, progress.fractionCompleted < 1 else { return }
            do {
                guard try database.item(id: item.id)?.categorySource != .manual else { return }
                try database.setCategory("contract_legal", for: [item.id])
                for id in fileIDs { try database.saveExtraction("Excerpt saved during conversion", for: id) }
                try database.markUsed(item.id, movesToFront: false)
                try database.markDeleted([item.id])
            } catch { Issue.record(error) }
        }

        switch operation {
        case "pin": try f.library.pin(item, convertsReferences: true, progress: progress)
        case "move": try f.library.moveIntoLibrary(item, progress: progress)
        default: try f.library.convertToCopy(item, progress: progress)
        }

        withExtendedLifetime(observation) {}
        let saved = try #require(try database.item(id: item.id))
        #expect(saved.category == "contract_legal")
        #expect(saved.categorySource == .manual)
        #expect(saved.classifiedAt != nil)
        #expect(saved.useCount == 1)
        #expect(saved.deletedAt != nil)
        #expect(saved.zone == (operation == "copy" ? .shelf : .library))
        for file in try f.library.files(in: saved) {
            #expect(file.categorySource == .manual)
            #expect(file.excerpt == "Excerpt saved during conversion")
            #expect(file.extractedAt != nil)
            #expect(file.storage == (operation == "move" ? .moved : .copy))
            #expect(f.store.contains(try #require(file.blobHash)))
        }
    }

    @Test(arguments: [false, true])
    func cancellingMultipleCopiesReclaimsCompletedContent(convertsReferences: Bool) throws {
        let f = try Fixture()
        let sources = try [f.file("a.bin"), f.file("b.bin")]
        let reference = convertsReferences ? try f.library.addFiles(sources, to: .shelf, as: .reference) : nil
        let progress = Progress()
        let observation = cancel(progress, at: 0.6)

        #expect(throws: CancellationError.self) {
            if let reference {
                try f.library.convertToCopy(reference, progress: progress)
            } else {
                _ = try f.library.addFiles(sources, to: .library, as: .copy, progress: progress)
            }
        }

        withExtendedLifetime(observation) {}
        #expect(f.storedCount == 0)
        #expect(f.stagingIsEmpty)
        #expect(f.trashIsEmpty)
        for source in sources { #expect(size(source) == Fixture.size) }
        #expect(try f.database.items(in: .library).isEmpty)
        if let reference {
            #expect(try f.database.files(in: reference).allSatisfy { $0.storage == .reference && $0.blobHash == nil })
        }
    }

    @Test(arguments: [false, true])
    func cancellingCopiesPreservesPreviouslyStoredContent(hasDatabaseReference: Bool) throws {
        let f = try Fixture()
        let existing = try f.file("existing.bin")
        let hash: String
        if hasDatabaseReference {
            hash = try #require(f.library.addFiles([existing], to: .library, as: .copy).blobHash)
        } else {
            hash = try f.store.importCopy(of: existing).hash
        }
        let progress = Progress()
        let observation = cancel(progress, at: 0.6)

        #expect(throws: CancellationError.self) {
            try f.library.addFiles([existing, f.file("new.bin")], to: .library, as: .copy, progress: progress)
        }

        withExtendedLifetime(observation) {}
        #expect(f.storedCount == 1)
        #expect(f.store.contains(hash))
        #expect(try Data(contentsOf: f.store.url(forHash: hash)) == Data(contentsOf: existing))
    }

    @Test func failedCopyInsertReclaimsOnlyNewContent() throws {
        let f = try Fixture()
        let existing = try f.file("existing.bin")
        let saved = try f.library.addFiles([existing], to: .library, as: .copy)
        try f.database.writer.write { db in
            try db.execute(
                sql: "CREATE TRIGGER reject_import BEFORE INSERT ON item BEGIN SELECT RAISE(ABORT, 'test'); END")
        }

        #expect(throws: (any Error).self) {
            try f.library.addFiles([existing, f.file("new.bin")], to: .library, as: .copy)
        }

        #expect(f.storedCount == 1)
        #expect(f.store.contains(try #require(saved.blobHash)))
        #expect(try f.database.items(in: .library).map(\.id) == [saved.id])
    }

    /// 多个文件共用一个进度，按字节数分配：小文件很快完成，不会让进度条一下跳到一半。
    @Test func filesShareOneProgressByBytes() throws {
        let f = try Fixture()
        let small = try f.file("small.bin", bytes: 1 << 20)
        let large = try f.file("large.bin", bytes: 3 << 20)
        let progress = Progress()
        let fractions = Fractions()
        let observation = progress.observe(\.fractionCompleted) { progress, _ in
            fractions.append(progress.fractionCompleted)
        }

        let stack = try f.library.addFiles([small, large], to: .library, as: .copy, progress: progress)

        withExtendedLifetime(observation) {}
        #expect(try f.database.files(in: stack).count == 2)
        #expect(progress.fractionCompleted == 1)
        #expect(fractions.values == fractions.values.sorted())
        // 第一个文件（总大小的 1/4）完成时，进度约为 25%
        #expect(fractions.values.contains { (0.2...0.3).contains($0) })
    }

    /// 第二个文件计算指纹时取消：两个原文件都放回原处，不留下半个堆（PRD-02 §9）。
    @Test func cancellingAStackOfCutsPutsEveryFileBack() throws {
        let f = try Fixture()
        let a = try f.file("a.bin")
        let b = try f.file("b.bin")
        let progress = Progress()
        let observation = cancel(progress, at: 0.75)

        #expect(throws: CancellationError.self) {
            try f.library.addFiles([a, b], to: .library, as: .moved, progress: progress)
        }

        withExtendedLifetime(observation) {}
        #expect(size(a) == Fixture.size)
        #expect(size(b) == Fixture.size)
        #expect(try f.database.items(in: .library).isEmpty)
        #expect(f.storedCount == 0)
        #expect(f.trashIsEmpty)
    }

    @Test func cancellingAConversionKeepsTheReference() throws {
        let f = try Fixture()
        let source = try f.file("a.bin")
        let item = try f.library.addFiles([source], to: .shelf, as: .reference)
        let progress = Progress()
        let observation = cancel(progress, at: 0.3)

        #expect(throws: CancellationError.self) { try f.library.convertToCopy(item, progress: progress) }

        withExtendedLifetime(observation) {}
        #expect(try f.database.item(id: item.id)?.storage == .reference)
        #expect(f.storedCount == 0)
    }

    private final class Fractions: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.withLock { stored } }
        func append(_ value: Double) { lock.withLock { stored.append(value) } }
    }
}
