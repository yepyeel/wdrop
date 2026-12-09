import Core
import Foundation

/// 内容库（PRD-02 §9、§11）：副本和剪切的文件按内容的 SHA-256 存放在 `blobs/` 中，相同内容只存一份（ST-50）。
///
/// 任何操作都不让用户丢文件（D-11、D-12）：库内部的路径不交给其他 App，拖出时先导出到 `outbox/`；
/// 剪切时先复制并校验，再把原文件移到废纸篓；多余的文件也只移到废纸篓，从不直接删除用户的文件。
public struct ContentStore: Sendable {
    /// 剪切时不能动的系统位置（PRD-02 §9）。
    package static let protectedPrefixes = ["/System/", "/Library/", "/usr/", "/bin/", "/sbin/", "/cores/"]

    public let paths: AppPaths
    // PRD-02 §9、ST-50：同一个库的所有副本共用这把锁，覆盖文件操作及其数据库登记。
    private let access = NSRecursiveLock()
    /// 把用户的文件移到废纸篓。测试中替换掉，不动真实的废纸篓。
    var moveToTrash: @Sendable (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
    /// 是否和内容库在同一个磁盘上。测试中替换掉，模拟跨磁盘剪切。
    var isOnLibraryVolume: @Sendable (URL, AppPaths) throws -> Bool = ContentStore.sameVolume
    /// 复制时是否先尝试 APFS 克隆。测试中关掉，模拟跨磁盘时的逐块复制和中途取消（ST-52）。
    var allowsCloning = true

    public init(paths: AppPaths) {
        self.paths = paths
    }

    package func withExclusiveAccess<T>(_ operation: () throws -> T) rethrows -> T {
        access.lock()
        defer { access.unlock() }
        return try operation()
    }

    /// 内容在库中的位置：`blobs/ab/abcdef…`，是一个文件或文件夹。
    public func url(forHash hash: String) -> URL {
        paths.blobs.appending(path: String(hash.prefix(2)), directoryHint: .isDirectory).appending(path: hash)
    }

    public func contains(_ hash: String) -> Bool {
        FileManager.default.fileExists(atPath: url(forHash: hash).path(percentEncoded: false))
    }

    /// 正在导入的内容先放在这里，确定指纹后再移到最终位置。
    var stagingDirectory: URL { paths.blobs.appending(path: ".staging", directoryHint: .isDirectory) }
    /// PRD-02 §9：新剪切内容在数据库提交前的保护标记。进程退出后仍能区分原文件和可删除的拷贝。
    private var pendingMovesDirectory: URL {
        paths.blobs.appending(path: ".pending-moves", directoryHint: .isDirectory)
    }

    // MARK: - 导入

    /// 复制一份进库（ST-51）：同一 APFS 卷内复制使用克隆，瞬间完成且初始不占额外空间；
    /// 保留扩展属性（如隔离属性，PRD-02 §12）。返回复制后内容的指纹。
    /// ST-52：`progress` 按复制和计算指纹各读写一遍计算；取消时抛出 `CancellationError`，库中不留下任何内容。
    public func importCopy(of source: URL, progress: Progress? = nil) throws -> (hash: String, byteSize: Int64) {
        let copy = try prepareCopy(of: source, progress: progress)
        return (copy.hash, copy.byteSize)
    }

    /// ST-52：批量操作失败时，只回收这次新建的内容，不碰之前已有的共享副本。
    struct PendingCopy {
        let hash: String
        let byteSize: Int64
        let installedNewContent: Bool
    }

    func prepareCopy(
        of source: URL, progress: Progress? = nil, requiresCloning: Bool = false,
        validate: ((URL) throws -> Void)? = nil
    ) throws -> PendingCopy {
        try withExclusiveAccess {
            let source = try resolve(source)
            try validate?(source)
            if requiresCloning, try !isOnLibraryVolume(source, paths) { throw CopyNeedsConfirmation() }
            try checkFreeSpace(for: source)
            let bytes = Self.byteSize(of: source)
            progress?.totalUnitCount = max(bytes * 2, 1)
            let staged = try stage()
            do {
                try FileCopier.copy(
                    source, to: staged, bytes: bytes, allowsCloning: allowsCloning,
                    requiresCloning: requiresCloning, progress: progress)
                return try commitCopy(staged, progress: progress)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                throw error
            }
        }
    }

    /// 剪切进库（PRD-02 §9）：先检查；同一磁盘直接移动（原子操作）；跨磁盘时复制、校验 SHA-256，
    /// 再把原文件移到废纸篓。任一步失败都回滚，原文件保持不变。
    public func importMove(of source: URL) throws -> (hash: String, byteSize: Int64) {
        try withExclusiveAccess {
            let move = try prepareMove(of: source)
            do {
                try finishMove(move)
                return (move.hash, move.byteSize)
            } catch {
                try rollbackMove(move)
                throw error
            }
        }
    }

    /// PRD-02 §9：数据库提交前保留每个原文件；去重时也不能提前丢弃它，回滚不触碰共享内容。
    struct PendingMove {
        let original: URL
        let recoveryURL: URL
        let hash: String
        let byteSize: Int64
        let installedNewContent: Bool
        let isUserFile: Bool
    }

    /// 调用者必须持有库的锁，直到数据库提交成功或所有文件回滚完成。
    /// ST-52：同一磁盘只计算一遍指纹；跨磁盘复制、计算拷贝的指纹、校验原文件，共三遍。取消时原文件保持不变。
    func prepareMove(of source: URL, progress: Progress? = nil) throws -> PendingMove {
        let source = try resolve(source)
        try checkCanMove(source)
        let staged = try stage()
        let sameVolume = try isOnLibraryVolume(source, paths)
        let bytes = Self.byteSize(of: source)
        progress?.totalUnitCount = max(bytes * (sameVolume ? 1 : 3), 1)
        do {
            if sameVolume {
                try FileManager.default.moveItem(at: source, to: staged)
            } else {
                try checkFreeSpace(for: source)
                try FileCopier.copy(source, to: staged, bytes: bytes, allowsCloning: allowsCloning, progress: progress)
            }
            let content = try ContentHasher.hash(of: staged, progress: progress)
            if !sameVolume {
                guard try ContentHasher.hash(of: source, progress: progress).hash == content.hash else {
                    throw StorageError.verificationFailed
                }
                try moveToTrash(source)
            }
            let destination = url(forHash: content.hash)
            let isNew = !FileManager.default.fileExists(atPath: destination.path)
            if isNew {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                // 必须先落下标记，再把唯一一份原文件移进 blobs；反过来会留下崩溃后误删的窗口。
                try protectPendingMove(content.hash, original: source)
                try FileManager.default.moveItem(at: staged, to: destination)
            }
            return PendingMove(
                original: source, recoveryURL: isNew ? destination : staged,
                hash: content.hash, byteSize: content.byteSize,
                installedNewContent: isNew, isUserFile: sameVolume)
        } catch {
            if !FileManager.default.fileExists(atPath: source.path) {
                // 剪切或跨磁盘移到废纸篓后失败：恢复原文件，恢复不了时保留在 staging 中。
                try? FileManager.default.moveItem(at: staged, to: source)
            } else if !sameVolume {
                try? FileManager.default.removeItem(at: staged)
            }
            throw error
        }
    }

    func finishMove(_ move: PendingMove) throws {
        if move.installedNewContent {
            try finishPendingMove(move.hash)
            return
        }
        if move.isUserFile {
            try moveToTrash(move.recoveryURL)
        } else {
            try FileManager.default.removeItem(at: move.recoveryURL)
        }
    }

    func rollbackMove(_ move: PendingMove) throws {
        do {
            let directory = move.original.deletingLastPathComponent()
            if Self.isOnUnmountedVolume(directory) { throw StorageError.destinationUnavailable }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: move.recoveryURL, to: Self.availableURL(for: move.original))
        } catch {
            // 恢复原目录失败时，未登记的原文件也不能被 ST-50 永久删除：转回只会进废纸篓的 staging。
            if move.installedNewContent {
                try FileManager.default.moveItem(at: move.recoveryURL, to: stage())
            }
            throw error
        }
        if move.installedNewContent { try? finishPendingMove(move.hash) }
    }

    /// 标记中记下原来的路径：剪切中途退出后，下次清理时能把文件放回原处（PRD-02 §9 第 6 步）。
    private func protectPendingMove(_ hash: String, original: URL) throws {
        try FileManager.default.createDirectory(at: pendingMovesDirectory, withIntermediateDirectories: true)
        try Data(original.path(percentEncoded: false).utf8)
            .write(to: pendingMovesDirectory.appending(path: hash), options: .atomic)
    }

    private func finishPendingMove(_ hash: String) throws {
        try FileManager.default.removeItem(at: pendingMovesDirectory.appending(path: hash))
    }

    /// PRD-02 §12：符号链接和替身解析到目标文件后再处理。
    package func resolve(_ url: URL) throws -> URL {
        let resolved = ((try? URL(resolvingAliasFileAt: url)) ?? url).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path(percentEncoded: false)) else {
            throw StorageError.notFound
        }
        guard FileManager.default.isReadableFile(atPath: resolved.path(percentEncoded: false)) else {
            throw StorageError.notReadable
        }
        return resolved
    }

    /// 剪切前的检查（PRD-02 §9 第 1 步）。
    func checkCanMove(_ source: URL) throws {
        let path = source.standardizedFileURL.path(percentEncoded: false)
        if Self.protectedPrefixes.contains(where: path.hasPrefix) {
            throw StorageError.protectedLocation
        }
        let root = paths.root.standardizedFileURL.path(percentEncoded: false)
        if path.hasPrefix(root.hasSuffix("/") ? root : root + "/") {
            throw StorageError.insideLibrary
        }
        let parent = source.deletingLastPathComponent().path(percentEncoded: false)
        guard FileManager.default.isWritableFile(atPath: parent) else {
            throw StorageError.parentNotWritable
        }
    }

    private func checkFreeSpace(for source: URL) throws {
        guard try !isOnLibraryVolume(source, paths) else { return }
        let needed = Self.allocatedSize(of: source)
        let available =
            (try? paths.blobs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? .max
        if needed > available {
            throw StorageError.notEnoughSpace(needed: needed, available: available)
        }
    }

    /// 文件或文件夹中内容的字节数（符号链接不算），用来计算进度（ST-52）。只读文件属性，不读取内容。
    public static func byteSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isDirectoryKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else { return Int64(values.fileSize ?? 0) }
        var total: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        for case let file as URL in enumerator ?? FileManager.DirectoryEnumerator() {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    /// 文件或文件夹占用的空间，只读文件属性，不读取内容。
    static func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isDirectoryKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else { return Int64(values.totalFileAllocatedSize ?? 0) }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        else { return 0 }
        var total: Int64 = 0
        while !Task.isCancelled, let file = autoreleasepool(invoking: { enumerator.nextObject() as? URL }) {
            total += Int64((try? file.resourceValues(forKeys: keys))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// 和内容库在同一个磁盘上：可以直接移动、克隆。
    @Sendable static func sameVolume(_ url: URL, _ paths: AppPaths) throws -> Bool {
        try FileManager.default.createDirectory(at: paths.blobs, withIntermediateDirectories: true)
        let key = URLResourceKey.volumeIdentifierKey
        guard let volume = try url.resourceValues(forKeys: [key]).volumeIdentifier,
            let library = try paths.blobs.resourceValues(forKeys: [key]).volumeIdentifier
        else { return false }
        return volume.isEqual(library)
    }

    private func stage() throws -> URL {
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        return stagingDirectory.appending(path: UUID().uuidString)
    }

    /// 副本计算指纹后移到最终位置，重复的拷贝可直接删除；剪切走 PendingMove 保留原文件到数据库提交。
    private func commitCopy(_ staged: URL, progress: Progress?) throws -> PendingCopy {
        let content = try ContentHasher.hash(of: staged, progress: progress)
        let destination = url(forHash: content.hash)
        let isNew = !FileManager.default.fileExists(atPath: destination.path(percentEncoded: false))
        if !isNew {
            try FileManager.default.removeItem(at: staged)
        } else {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: staged, to: destination)
        }
        return PendingCopy(hash: content.hash, byteSize: content.byteSize, installedNewContent: isNew)
    }

    // MARK: - 导出

    /// 拖出副本和剪切条目时先导出一份（ST-31，D-11）：库中的文件始终不动。同一磁盘使用 APFS 克隆。
    public func exportForDrag(_ hash: String, named name: String) throws -> URL {
        let directory = paths.outbox.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: Self.fileName(name))
        try FileManager.default.copyItem(at: try existing(hash), to: destination)
        return destination
    }

    /// 没有原文件的内容（如剪贴板中的图片）拖出时，写成 `outbox/` 中的文件交出去：网页的上传框只接收文件。
    public func exportForDrag(_ data: Data, named name: String) throws -> URL {
        let directory = paths.outbox.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: Self.fileName(name))
        try data.write(to: destination)
        return destination
    }

    /// MC-12: write a clipboard image into the same isolated outbox used for file exports.
    package func exportForAgent(_ data: Data, named name: String) throws -> URL {
        try withOutboxDirectory { directory in
            let destination = directory.appending(path: Self.fileName(name))
            try data.write(to: destination, options: .atomic)
            return destination
        }
    }

    /// MC-12、D-11: publish a cancellable independent copy in a uniquely owned directory.
    package func exportForAgent(_ hash: String, named name: String, validate: (URL) throws -> Void) throws -> URL {
        try withOutboxDirectory { directory in
            let destination = try export(hash, named: name, to: directory)
            try validate(destination)
            return destination
        }
    }

    private func withOutboxDirectory(_ export: (URL) throws -> URL) throws -> URL {
        let manager = FileManager.default
        let directory = paths.outbox.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            return try export(directory)
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    /// 导出到用户选择的文件夹（PRD-02 §8「导出到…」）；同名时自动加序号（PRD-02 §12）。
    /// ST-52：取消时删除导出了一半的文件。
    public func export(_ hash: String, named name: String, to directory: URL, progress: Progress? = nil) throws -> URL {
        let source = try existing(hash)
        let destination = Self.availableURL(for: directory.appending(path: Self.fileName(name)))
        let bytes = Self.byteSize(of: source)
        progress?.totalUnitCount = max(bytes, 1)
        try FileCopier.copy(source, to: destination, bytes: bytes, allowsCloning: allowsCloning, progress: progress)
        return destination
    }

    /// 放回原处（PRD-02 §8、§9）：复制一份回去，库中的内容由调用者在数据库提交后清除。
    /// 原位置已有同名文件时保留两者，新文件名加「 2」；原目录不存在时重新创建。
    public func putBack(_ hash: String, to original: URL, progress: Progress? = nil) throws -> URL {
        let source = try existing(hash)
        let directory = original.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            // 原磁盘没有连接时不能在 /Volumes 下面建出一个同名目录
            if Self.isOnUnmountedVolume(directory) {
                throw StorageError.destinationUnavailable
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let destination = Self.availableURL(for: original)
        let bytes = Self.byteSize(of: source)
        progress?.totalUnitCount = max(bytes, 1)
        // PRD-02 §9：复制完成前不占用最终文件名；失败或取消时只清除我们自己的临时拷贝。
        let temporary = directory.appending(path: ".wdrop-restore-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let copy = temporary.appending(path: destination.lastPathComponent)
        try FileCopier.copy(source, to: copy, bytes: bytes, allowsCloning: allowsCloning, progress: progress)
        try FileManager.default.moveItem(at: copy, to: destination)
        return destination
    }

    private func existing(_ hash: String) throws -> URL {
        let url = url(forHash: hash)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw StorageError.notFound
        }
        return url
    }

    /// PRD-02 §9、ST-50：放回成功、数据库确认没有其他条目引用后，清除库内留下的拷贝。
    func removeContent(_ hash: String) throws {
        try FileManager.default.removeItem(at: url(forHash: hash))
    }

    /// `/Volumes/名称/…` 中的磁盘没有连接。
    static func isOnUnmountedVolume(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        guard components.count >= 3, components[1] == "Volumes" else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/" + components[2])
    }

    /// iCloud Drive 等只在本地留了占位、内容还没有下载的文件（`SF_DATALESS`）。
    /// 读取它的内容会触发下载，引用不能这样做（PRD-02 §12）。
    public static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else { return false }
        return info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// 文件名中不能有 `/`；没有名字时用「Item」。
    static func fileName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Item" : cleaned
    }

    /// 同名时依次尝试「名称 2.扩展名」「名称 3.扩展名」……
    static func availableURL(for url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return url }
        let directory = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = ext.isEmpty ? url.lastPathComponent : String(url.lastPathComponent.dropLast(ext.count + 1))
        for number in 2... {
            let name = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            let candidate = directory.appending(path: name)
            if !FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        return url
    }

    // MARK: - 清理

    /// ST-50：没有条目再使用的内容移出内容库。返回清理的数量。
    /// 上次没有完成的导入（崩溃时留在暂存目录中）移到废纸篓：里面可能是用户剪切进来的原文件。
    @discardableResult
    public func removeUnusedContent(keeping hashes: Set<String>) throws -> Int {
        try withExclusiveAccess { try removeUnusedContentLocked(keeping: hashes) }
    }

    private func removeUnusedContentLocked(keeping hashes: Set<String>) throws -> Int {
        let manager = FileManager.default
        // PRD-02 §9：剪切中途退出时，新 blob 可能还没登记，不能永久删除：放回原处，放不回去时移到废纸篓。
        // 若数据库已经提交则保留 blob。恢复失败时抛出并保留标记，不能继续下面的普通清理。
        if manager.fileExists(atPath: pendingMovesDirectory.path) {
            for marker in try manager.contentsOfDirectory(at: pendingMovesDirectory, includingPropertiesForKeys: nil) {
                let hash = marker.lastPathComponent
                guard hash.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else {
                    continue
                }
                if !hashes.contains(hash), contains(hash) { try recoverInterruptedMove(hash, marker: marker) }
                try manager.removeItem(at: marker)
            }
        }
        if manager.fileExists(atPath: stagingDirectory.path(percentEncoded: false)) {
            for leftover in try manager.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil) {
                try? moveToTrash(leftover)
            }
        }
        guard manager.fileExists(atPath: paths.blobs.path(percentEncoded: false)) else { return 0 }
        var removed = 0
        for prefix in try manager.contentsOfDirectory(at: paths.blobs, includingPropertiesForKeys: nil)
        where prefix.lastPathComponent.count == 2 {
            for blob in try manager.contentsOfDirectory(at: prefix, includingPropertiesForKeys: nil)
            where !hashes.contains(blob.lastPathComponent) {
                try manager.removeItem(at: blob)
                removed += 1
            }
        }
        return removed
    }

    /// PRD-02 §9 第 6 步：剪切中途退出、没有登记的内容放回原处，就像这次剪切没有发生；
    /// 原位置用不了（磁盘没有连接、原目录被占用）时，改回原来的文件名再移到废纸篓，用户在废纸篓中认得出来。
    private func recoverInterruptedMove(_ hash: String, marker: URL) throws {
        let blob = url(forHash: hash)
        // 旧版本的标记没有记下路径
        guard let path = try? String(contentsOf: marker, encoding: .utf8), !path.isEmpty else {
            return try moveToTrash(blob)
        }
        let original = URL(filePath: path)
        do {
            let directory = original.deletingLastPathComponent()
            if Self.isOnUnmountedVolume(directory) {
                throw StorageError.destinationUnavailable
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: blob, to: Self.availableURL(for: original))
        } catch {
            let folder = try stage()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let named = folder.appending(path: original.lastPathComponent)
            try FileManager.default.moveItem(at: blob, to: named)
            do {
                try moveToTrash(named)
            } catch {
                // 移到废纸篓失败时放回原位，保留标记，下次清理时再试
                try FileManager.default.moveItem(at: named, to: blob)
                throw error
            }
        }
    }

    /// ST-31：`outbox/` 中早于 `date` 的导出文件自动清理。导出文件是 wdrop 自己生成的拷贝，可以直接删除。
    @discardableResult
    public func removeExports(olderThan date: Date) throws -> Int {
        let manager = FileManager.default
        guard manager.fileExists(atPath: paths.outbox.path(percentEncoded: false)) else { return 0 }
        var removed = 0
        for export in try manager.contentsOfDirectory(at: paths.outbox, includingPropertiesForKeys: [.creationDateKey])
        {
            let created = try export.resourceValues(forKeys: [.creationDateKey]).creationDate ?? .distantPast
            if created < date {
                try manager.removeItem(at: export)
                removed += 1
            }
        }
        return removed
    }
}
