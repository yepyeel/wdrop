import Foundation
import GRDB

/// UP-07：改数据库结构之前先备份一份，迁移的结果有问题时还能恢复。
/// 备份里有剪贴板内容，所以不长期保存，否则用户删除的内容会一直留在这里（D-67）。
extension AppDatabase {
    static let maximumBackups = 3
    static let backupLifetime: TimeInterval = 30 * 24 * 60 * 60

    /// 有待执行的迁移时备份。新建的数据库没有内容，不用备份。失败时抛出错误，这次不迁移，原来的数据不动。
    static func backUpBeforeMigrating(
        _ pool: DatabasePool, migrator: DatabaseMigrator, to directory: URL
    ) throws {
        let schema: String? = try pool.read { db in
            guard try !migrator.hasCompletedMigrations(db) else { return nil }
            return try migrator.appliedMigrations(db).last
        }
        guard let schema else { return }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let time = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted).format(.now)
        let backup = directory.appending(path: "wdrop-\(time)-\(schema).sqlite")
        // 写完才改名，中途退出时不会留下看起来完整的备份
        let partial = backup.appendingPathExtension("partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        let destination = try DatabaseQueue(path: partial.path(percentEncoded: false))
        try pool.backup(to: destination)
        try destination.close()
        try FileManager.default.moveItem(at: partial, to: backup)
    }

    /// 只留最新的几份，超过期限的也删掉。删除失败不影响打开数据库，下次启动再试。
    static func pruneBackups(in directory: URL, now: Date = .now) {
        let manager = FileManager.default
        guard
            let files = try? manager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.creationDateKey])
        else { return }
        let backups =
            files
            .filter { $0.pathExtension == "sqlite" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? now) }
            .sorted { $0.1 > $1.1 }
        for (index, (url, created)) in backups.enumerated()
        where index >= maximumBackups || now.timeIntervalSince(created) > backupLifetime {
            try? manager.removeItem(at: url)
        }
        // 上次备份中途退出留下的半成品
        for file in files where file.pathExtension != "sqlite" {
            try? manager.removeItem(at: file)
        }
    }
}
