import Core
import Foundation
import Testing

@testable import Storage

/// 内容库（PRD-02 §9、§11）。每个测试使用自己的临时目录，不动真实的废纸篓。
final class ContentStoreTests {
    private let root: URL
    private let files: URL
    private var store: ContentStore
    /// 移到废纸篓的文件改为移到这里，测试结束后一起删除。
    private let trash: URL

    init() throws {
        root = URL.temporaryDirectory.appending(path: "wdrop-storage-\(UUID())", directoryHint: .isDirectory)
        files = root.appending(path: "Files", directoryHint: .isDirectory)
        trash = root.appending(path: "Trash", directoryHint: .isDirectory)
        for directory in [files, trash] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        store = ContentStore(paths: AppPaths(root: root.appending(path: "wdrop", directoryHint: .isDirectory)))
        let trash = trash
        store.moveToTrash = { url in
            try FileManager.default.moveItem(at: url, to: trash.appending(path: UUID().uuidString))
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeFile(_ name: String, _ contents: String, in directory: URL? = nil) throws -> URL {
        let url = (directory ?? files).appending(path: name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func contents(of url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    private var trashedCount: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: trash.path(percentEncoded: false)).count) ?? 0
    }

    // MARK: - 复制

    @Test func copyKeepsTheOriginalAndStoresContentByHash() throws {
        let source = try makeFile("发票.pdf", "invoice")

        let stored = try store.importCopy(of: source)

        #expect(try contents(of: source) == "invoice")
        #expect(try contents(of: store.url(forHash: stored.hash)) == "invoice")
        #expect(stored.byteSize == 7)
    }

    /// ST-50：相同的内容只存一份；多出来的拷贝是 wdrop 自己的，直接删除，不进废纸篓。
    @Test func sameContentIsStoredOnce() throws {
        let first = try store.importCopy(of: try makeFile("a.txt", "same"))
        let second = try store.importCopy(of: try makeFile("b.txt", "same"))
        let other = try store.importCopy(of: try makeFile("c.txt", "other"))

        #expect(first.hash == second.hash)
        #expect(first.hash != other.hash)
        #expect(trashedCount == 0)
    }

    @Test func foldersAreStoredAsAWhole() throws {
        let folder = files.appending(path: "素材", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder.appending(path: "子目录", directoryHint: .isDirectory), withIntermediateDirectories: true)
        _ = try makeFile("a.txt", "a", in: folder)
        _ = try makeFile("b.txt", "b", in: folder.appending(path: "子目录"))

        let stored = try store.importCopy(of: folder)

        let copy = store.url(forHash: stored.hash)
        #expect(try contents(of: copy.appending(path: "子目录/b.txt")) == "b")
        #expect(stored.byteSize == 2)
        #expect(try ContentHasher.hash(of: folder).hash == stored.hash)
    }

    /// ST-50：空文件和空文件夹无论导入顺序如何，都必须保持各自的类型。
    @Test(arguments: [false, true])
    func emptyFilesAndDirectoriesNeverShareContent(directoryFirst: Bool) throws {
        let file = try makeFile("empty.txt", "")
        let directory = files.appending(path: "empty-folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = directoryFirst ? [directory, file] : [file, directory]
        let stored = try urls.map { try store.importCopy(of: $0) }

        #expect(stored[0].hash != stored[1].hash)
        for (source, content) in zip(urls, stored) {
            let exported = try store.exportForDrag(content.hash, named: source.lastPathComponent)
            #expect(try exported.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == (source == directory))
        }
    }

    /// ST-50：文件内容不能冒充下一个目录条目的头部；这是编码歧义，不是 SHA-256 碰撞。
    @Test func directoryEntryBoundariesAreUnambiguous() throws {
        let one = files.appending(path: "one")
        let two = files.appending(path: "two")
        for directory in [one, two] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        _ = try makeFile("a", "xb\u{0}f\u{0}y", in: one)
        _ = try makeFile("a", "x", in: two)
        _ = try makeFile("b", "y", in: two)

        #expect(try ContentHasher.hash(of: one).hash != ContentHasher.hash(of: two).hash)
        let raw = try makeFile("raw", "a\u{0}f\u{0}xb\u{0}f\u{0}y")
        #expect(try ContentHasher.hash(of: raw).hash != ContentHasher.hash(of: one).hash)
    }

    /// 更换指纹编码不改动旧条目的路径，已有内容仍能直接导出。
    @Test func legacyContentHashesRemainReadable() throws {
        let oldHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let legacy = store.url(forHash: oldHash)
        try FileManager.default.createDirectory(
            at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: legacy)

        let exported = try store.exportForDrag(oldHash, named: "old.txt")
        #expect(try Data(contentsOf: exported).isEmpty)
        #expect(store.contains(oldHash))
    }

    // MARK: - 剪切

    @Test func moveOnTheSameDiskMovesTheFile() throws {
        let source = try makeFile("身份证.pdf", "id")

        let stored = try store.importMove(of: source)

        #expect(!FileManager.default.fileExists(atPath: source.path(percentEncoded: false)))
        #expect(try contents(of: store.url(forHash: stored.hash)) == "id")
        #expect(trashedCount == 0)
    }

    /// PRD-02 §9：跨磁盘时先复制、校验，再把原文件移到废纸篓，不直接删除。
    @Test func moveAcrossDisksTrashesTheOriginal() throws {
        store.isOnLibraryVolume = { _, _ in false }
        let source = try makeFile("报价单.xlsx", "quote")

        let stored = try store.importMove(of: source)

        #expect(!FileManager.default.fileExists(atPath: source.path(percentEncoded: false)))
        #expect(try contents(of: store.url(forHash: stored.hash)) == "quote")
        #expect(trashedCount == 1)
    }

    /// PRD-02 §9 第 6 步：原文件移不到废纸篓时回滚，原文件不变，库中没有残留。
    @Test func failedMoveLeavesTheOriginalUntouched() throws {
        store.isOnLibraryVolume = { _, _ in false }
        store.moveToTrash = { _ in throw StorageError.parentNotWritable }
        let source = try makeFile("合同.pdf", "contract")

        #expect(throws: StorageError.parentNotWritable) {
            try store.importMove(of: source)
        }
        #expect(try contents(of: source) == "contract")
        #expect(try store.removeUnusedContent(keeping: []) == 0)
    }

    @Test func cannotMoveProtectedOrLibraryFiles() throws {
        #expect(throws: StorageError.protectedLocation) {
            try store.checkCanMove(URL(filePath: "/System/Library/CoreServices/SystemVersion.plist"))
        }
        let inside = store.paths.root.appending(path: "wdrop.sqlite")
        #expect(throws: StorageError.insideLibrary) {
            try store.checkCanMove(inside)
        }
    }

    @Test func cannotMoveWhenTheFolderIsReadOnly() throws {
        let folder = files.appending(path: "只读", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = try makeFile("a.txt", "a", in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        #expect(throws: StorageError.parentNotWritable) {
            try store.importMove(of: source)
        }
        #expect(try contents(of: source) == "a")
    }

    // MARK: - 导出和放回原处

    /// ST-31、D-11：拖出时交出导出的文件，库中的文件始终不动。
    @Test func exportForDragLeavesTheStoredContent() throws {
        let stored = try store.importCopy(of: try makeFile("海报.png", "poster"))

        let exported = try store.exportForDrag(stored.hash, named: "海报.png")

        #expect(exported.lastPathComponent == "海报.png")
        #expect(exported.path(percentEncoded: false).hasPrefix(store.paths.outbox.path(percentEncoded: false)))
        try FileManager.default.removeItem(at: exported)
        #expect(store.contains(stored.hash))
    }

    /// PRD-02 §12：导出到同一目录时自动加序号。
    @Test func exportAddsANumberWhenTheNameIsTaken() throws {
        let stored = try store.importCopy(of: try makeFile("a.txt", "a"))
        let destination = root.appending(path: "Export", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = try makeFile("a.txt", "existing", in: destination)

        let exported = try store.export(stored.hash, named: "a.txt", to: destination)

        #expect(exported.lastPathComponent == "a 2.txt")
        #expect(try contents(of: destination.appending(path: "a.txt")) == "existing")
    }

    /// PRD-02 §9：放回原处时原目录不存在就重新创建；有同名文件时保留两者。
    @Test func putBackRecreatesTheFolderAndKeepsBothFiles() throws {
        let source = try makeFile("a.txt", "moved")
        let stored = try store.importMove(of: source)
        let original = files.appending(path: "消失的目录/a.txt")

        let first = try store.putBack(stored.hash, to: original)
        let second = try store.putBack(stored.hash, to: original)

        #expect(first == original)
        #expect(second.lastPathComponent == "a 2.txt")
        #expect(try contents(of: second) == "moved")
        // 放回只复制一份；库中的内容由 Library 在数据库提交后清除
        #expect(store.contains(stored.hash))
    }

    @Test func putBackToADisconnectedDiskFails() throws {
        let stored = try store.importCopy(of: try makeFile("a.txt", "a"))
        let original = URL(filePath: "/Volumes/wdrop-不存在的磁盘-\(UUID())/a.txt")

        #expect(throws: StorageError.destinationUnavailable) {
            try store.putBack(stored.hash, to: original)
        }
    }

    // MARK: - 清理

    /// PRD-02 §9：原目录在回滚前被占用时，未登记的原文件也只能进废纸篓，不能被清理永久删除。
    @Test func failedRollbackPreservesTheOriginalForRecovery() throws {
        let source = try makeFile("a.txt", "keep me")
        let pending = try store.prepareMove(of: source)
        try FileManager.default.removeItem(at: files)
        try Data("occupied".utf8).write(to: files)

        #expect(throws: (any Error).self) { try store.rollbackMove(pending) }
        try store.removeUnusedContent(keeping: [])

        let recovered = try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)
        #expect(recovered.count == 1)
        #expect(try contents(of: #require(recovered.first)) == "keep me")
    }

    @Test func removesOnlyUnusedContent() throws {
        let kept = try store.importCopy(of: try makeFile("a.txt", "a"))
        let unused = try store.importCopy(of: try makeFile("b.txt", "b"))

        #expect(try store.removeUnusedContent(keeping: [kept.hash]) == 1)
        #expect(store.contains(kept.hash))
        #expect(!store.contains(unused.hash))
    }

    /// 崩溃时留在暂存目录中的可能是用户剪切进来的原文件：移到废纸篓，不直接删除。
    @Test func leftoverImportsGoToTheTrash() throws {
        try FileManager.default.createDirectory(at: store.stagingDirectory, withIntermediateDirectories: true)
        _ = try makeFile("leftover", "user file", in: store.stagingDirectory)

        try store.removeUnusedContent(keeping: [])

        #expect(trashedCount == 1)
    }

    @Test func removesOldExports() throws {
        let stored = try store.importCopy(of: try makeFile("a.txt", "a"))
        _ = try store.exportForDrag(stored.hash, named: "a.txt")

        #expect(try store.removeExports(olderThan: .now.addingTimeInterval(-3_600)) == 0)
        #expect(try store.removeExports(olderThan: .now.addingTimeInterval(1)) == 1)
    }
}
