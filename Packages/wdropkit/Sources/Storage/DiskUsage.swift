import Core
import Foundation

/// ST-53：wdrop 的数据目录在磁盘上占用的空间，只读文件属性，不读取内容。
public struct DiskUsage: Equatable, Sendable {
    /// 数据库文件（含 WAL）和迁移前的备份（UP-07），剪贴板保存的各种格式都在这里面。
    public var database: Int64 = 0
    /// 内容库中的文件（副本、剪切）。同一卷内克隆的文件和原文件共用数据块，这里仍按文件占用的空间计算。
    public var content: Int64 = 0
    /// 缩略图缓存和拖出时导出的文件，可以随时重建或自动清理。
    public var cache: Int64 = 0
    /// U-08、ST-53：当前可以安全清理的缓存（全部缩略图与已过期导出；仍在有效期内的导出不计入）。
    public var clearableCache: Int64 = 0

    public init() {}

    public var total: Int64 { database + content + cache }
}

extension Library {
    /// 在后台调用：文件夹很大时要逐个读取文件属性。
    public func diskUsage(
        now: Date = .now, exportRetention: TimeInterval = CleanupPolicy().exportRetention
    ) -> DiskUsage {
        let paths = store.paths
        var usage = DiskUsage()
        let database = paths.database.path(percentEncoded: false)
        usage.database = ["", "-wal", "-shm"].reduce(ContentStore.allocatedSize(of: paths.backups)) {
            $0 + ContentStore.allocatedSize(of: URL(filePath: database + $1))
        }
        usage.content = ContentStore.allocatedSize(of: paths.blobs)
        let thumbnails = ContentStore.allocatedSize(of: paths.thumbnails)
        let outbox = Self.outboxUsage(in: paths.outbox, olderThan: now.addingTimeInterval(-exportRetention))
        usage.cache = thumbnails + outbox.total
        usage.clearableCache = thumbnails + outbox.expired
        return usage
    }

    /// U-08、ST-53：立即清除全部缩略图并按既有保留期清理已过期导出，保留仍在有效期内的交付文件、缓存目录及库内原件。
    public func clearCache(
        now: Date = .now, exportRetention: TimeInterval = CleanupPolicy().exportRetention
    ) throws {
        guard isStorageAvailable else { throw StorageError.databaseUnavailable }
        defer { NotificationCenter.default.post(name: Self.didCleanUp, object: database.writer) }
        try store.withExclusiveAccess {
            let manager = FileManager.default
            if let children = try Self.directoryChildrenIfPresent(store.paths.thumbnails, manager: manager) {
                for child in children {
                    do {
                        try manager.removeItem(at: child)
                    } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                        continue
                    }
                }
            }
            if try Self.verifyDirectoryIfPresent(store.paths.outbox, manager: manager) {
                try store.removeExports(olderThan: now.addingTimeInterval(-exportRetention))
            }
        }
    }

    private static func verifyDirectoryIfPresent(_ directory: URL, manager: FileManager) throws -> Bool {
        do {
            // 去掉目录末尾的斜杠，检查目录本身，避免跟随符号链接清理其他位置。
            let path = directory.path(percentEncoded: false)
            let entryPath = path.hasSuffix("/") ? String(path.dropLast()) : path
            let attributes = try manager.attributesOfItem(atPath: entryPath)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw POSIXError(.ENOTDIR) }
            return true
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return false
        }
    }

    private static func directoryChildrenIfPresent(_ directory: URL, manager: FileManager) throws -> [URL]? {
        guard try verifyDirectoryIfPresent(directory, manager: manager) else { return nil }
        return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    /// 单次遍历 `outbox` 同时汇总总占用和已过期导出占用，避免重复扫描整个导出目录。
    private static func outboxUsage(in outbox: URL, olderThan cutoff: Date) -> (total: Int64, expired: Int64) {
        let manager = FileManager.default
        guard (try? verifyDirectoryIfPresent(outbox, manager: manager)) == true else {
            return (ContentStore.allocatedSize(of: outbox), 0)
        }
        let keys: [URLResourceKey] = [.creationDateKey, .totalFileAllocatedSizeKey, .isDirectoryKey]
        guard let exports = try? manager.contentsOfDirectory(at: outbox, includingPropertiesForKeys: keys) else {
            return (0, 0)
        }
        let keySet = Set(keys)
        var total: Int64 = 0
        var expired: Int64 = 0
        for export in exports {
            if Task.isCancelled { break }
            autoreleasepool {
                let values = try? export.resourceValues(forKeys: keySet)
                let isDirectory = values?.isDirectory == true
                let selfAllocated = Int64(values?.totalFileAllocatedSize ?? 0)
                let size = isDirectory ? ContentStore.allocatedSize(of: export) : selfAllocated
                total += isDirectory ? (size + selfAllocated) : size
                let created = values?.creationDate ?? .distantPast
                if created < cutoff {
                    expired += size
                }
            }
        }
        return (total, expired)
    }
}
