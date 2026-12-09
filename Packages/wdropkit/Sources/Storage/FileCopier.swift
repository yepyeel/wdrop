import Darwin
import Foundation

/// MC-20、ST-21：需要直接克隆，但当前文件必须实际复制。
package struct CopyNeedsConfirmation: Error {}

/// ST-52：带进度、可以取消的复制。同一 APFS 卷内克隆（ST-51），瞬间完成，中途没有进度；
/// 否则逐块复制，每复制约 1 MB 更新一次进度。和 `FileManager.copyItem` 一样保留扩展属性、时间和符号链接（PRD-02 §12）。
enum FileCopier {
    /// 把 `source` 复制到 `destination`，复制的字节数记到 `progress` 上，完成时补足到 `bytes`。
    /// 取消时抛出 `CancellationError`；取消或出错时删除复制了一半的目标，原文件不动。目标已存在时不覆盖。
    static func copy(
        _ source: URL, to destination: URL, bytes: Int64, allowsCloning: Bool = true,
        requiresCloning: Bool = false, progress: Progress?
    ) throws {
        try checkCancellation(progress)
        guard allowsCloning || !requiresCloning else { throw CopyNeedsConfirmation() }
        // ST-22、ST-52：先复制到目标卷上本次独占的目录，全部完成后才交出最终名称。
        // 内部 EEXIST 和发布时的同名冲突都只清理自己的临时内容，不碰既有目标。
        var info = stat()
        if lstat(destination.path, &info) == 0 { throw POSIXError(.EEXIST) }
        let temporary = destination.deletingLastPathComponent().appending(path: ".wdrop-copy-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let staged = temporary.appending(path: destination.lastPathComponent)
        let context = Context(source: source, progress: progress, requiresCloning: requiresCloning)
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
        if allowsCloning {
            flags |= copyfile_flags_t(COPYFILE_CLONE)
        }
        let (result, code) = withExtendedLifetime(context) {
            let result = copyfile(
                source.path(percentEncoded: false), staged.path(percentEncoded: false), state, flags)
            return (result, context.failure != 0 ? context.failure : errno)
        }
        if context.copyNeedsConfirmation { throw CopyNeedsConfirmation() }
        guard result == 0 else {
            throw error(for: code, cancelled: context.cancelled, source: source, destination: destination, bytes: bytes)
        }
        // PRD-02 §12：AppleDouble 是对应文件的元数据。先复制正文，再解包到对应文件，
        // 避免与 exFAT 为扩展属性自动创建的 ._* 冲突，同时保留资源分支、隔离属性等。
        for metadata in context.metadata {
            try checkCancellation(progress)
            if copyfile(
                metadata.source.path, metadata.destination.path, nil,
                copyfile_flags_t(COPYFILE_UNPACK | COPYFILE_NOFOLLOW)) != 0
            {
                throw error(for: errno, cancelled: false, source: source, destination: destination, bytes: bytes)
            }
        }
        try checkCancellation(progress)
        try FileManager.default.moveItem(at: staged, to: destination)
        progress?.completedUnitCount += max(bytes - context.reported, 0)
    }

    static func checkCancellation(_ progress: Progress?) throws {
        if progress?.isCancelled == true {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private final class Context {
        let source: URL
        let sourcePath: String
        let progress: Progress?
        let requiresCloning: Bool
        var copyNeedsConfirmation = false
        /// 已经记到进度上的字节数。
        var reported: Int64 = 0
        /// 当前文件已复制的字节数；复制文件夹时每个文件从 0 开始。
        var current: Int64 = 0
        var cancelled = false
        var failure: Int32 = 0
        var metadata: [(source: URL, destination: URL)] = []

        init(source: URL, progress: Progress?, requiresCloning: Bool) {
            self.source = source
            self.sourcePath = source.path
            self.progress = progress
            self.requiresCloning = requiresCloning
        }
    }

    /// 复制文件夹时，出错和取消都必须返回 `COPYFILE_QUIT`：返回 `COPYFILE_CONTINUE` 会跳过出错的文件，
    /// 最后仍然报告成功，得到一份不完整的拷贝。
    private static let callback: copyfile_callback_t = { what, stage, state, source, destination, rawContext in
        guard let rawContext else { return COPYFILE_CONTINUE }
        let context = Unmanaged<Context>.fromOpaque(rawContext).takeUnretainedValue()
        if context.progress?.isCancelled == true || Task.isCancelled {
            context.cancelled = true
            return COPYFILE_QUIT
        }
        if stage == COPYFILE_ERR || what == COPYFILE_RECURSE_ERROR {
            context.failure = errno
            return COPYFILE_QUIT
        }
        // 递归克隆不支持 COPYFILE_CLONE_FORCE。COPYFILE_CLONE 只有退回复制正文时才发出这个回调。
        if context.requiresCloning, what == COPYFILE_COPY_DATA {
            context.copyNeedsConfirmation = true
            return COPYFILE_QUIT
        }
        switch (what, stage) {
        case (COPYFILE_RECURSE_FILE, COPYFILE_START):
            context.current = 0
            // 绝大多数文件不是 `._*` AppleDouble 伴随文件：先零分配检查 C 字符串文件名，再构造 URL。
            if let source, let destination, hasAppleDoublePrefix(source) {
                let sourceString = String(cString: source)
                if sourceString != context.sourcePath {
                    let sourceURL = URL(filePath: sourceString)
                    if let target = metadataTarget(for: sourceURL) {
                        let output = URL(filePath: String(cString: destination))
                            .deletingLastPathComponent().appending(path: target.lastPathComponent)
                        context.metadata.append((sourceURL, output))
                        return COPYFILE_SKIP
                    }
                }
            }
        case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS):
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            let delta = Int64(copied) - context.current
            context.current = Int64(copied)
            context.reported += delta
            context.progress?.completedUnitCount += delta
        default:
            break
        }
        return COPYFILE_CONTINUE
    }

    @inline(__always)
    private static func hasAppleDoublePrefix(_ path: UnsafePointer<CChar>) -> Bool {
        let slash = strrchr(path, Int32(UInt8(ascii: "/")))
        let base: UnsafePointer<CChar> = slash.map { UnsafePointer($0.advanced(by: 1)) } ?? path
        return base[0] == CChar(UInt8(ascii: ".")) && base[1] == CChar(UInt8(ascii: "_")) && base[2] != 0
    }

    /// 只识别带 AppleDouble 魔数、版本且有对应普通文件/目录的伴随文件。
    /// 用户自己的 ._* 文件、孤立伴随文件和符号链接照常复制，不能只按名字丢弃。
    private static func metadataTarget(for source: URL) -> URL? {
        let name = source.lastPathComponent
        guard name.hasPrefix("._"), name.count > 2 else { return nil }
        let targetName = String(name.dropFirst(2))
        guard targetName != ".", targetName != ".." else { return nil }
        var info = stat()
        guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let target = source.deletingLastPathComponent().appending(path: targetName)
        guard lstat(target.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR,
            let handle = try? FileHandle(forReadingFrom: source)
        else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8),
            header == Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        else { return nil }
        return target
    }

    private static func error(for code: Int32, cancelled: Bool, source: URL, destination: URL, bytes: Int64)
        -> any Error
    {
        if cancelled || code == ECANCELED {
            return CancellationError()
        }
        switch code {
        case EACCES, EPERM:
            return StorageError.notReadable
        case ENOSPC:
            let available =
                (try? destination.deletingLastPathComponent()
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            return StorageError.notEnoughSpace(needed: bytes, available: available ?? 0)
        default:
            // PRD-02 §12：复制过程中拔出外置盘
            if ContentStore.isOnUnmountedVolume(source) {
                return StorageError.destinationUnavailable
            }
            return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
