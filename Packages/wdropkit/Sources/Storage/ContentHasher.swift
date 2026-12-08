import CryptoKit
import Foundation

/// 内容指纹（ST-50）：文件内容的 SHA-256；文件夹和文件包（如 .app）按其中的每个路径和内容计算。
public enum ContentHasher {
    private static let chunkSize = 1_048_576

    /// 返回十六进制的指纹和总字节数。读取的字节数记到 `progress` 上，取消时抛出 `CancellationError`（ST-52）。
    public static func hash(of url: URL, progress: Progress? = nil) throws -> (hash: String, byteSize: Int64) {
        var hasher = SHA256()
        var byteSize: Int64 = 0
        let directory = try isDirectory(url)
        // ST-50：版本、根类型和字段长度都参与指纹，空文件不能与空目录共享同一份内容。
        // 旧条目仍按数据库中的 blobHash 读取，不需要改动已有文件。
        field("wdrop content v2", into: &hasher)
        field(directory ? "directory" : "file", into: &hasher)
        if directory {
            // 按相对路径排序，内容相同的文件夹总是得到同一个指纹
            let entries = try contents(of: url).sorted { $0.path < $1.path }
            for entry in entries {
                field(entry.path, into: &hasher)
                field(entry.kind, into: &hasher)
                switch entry.kind {
                case "f":
                    let content = try hash(of: entry.url, progress: progress)
                    field(content.hash, into: &hasher)
                    byteSize += content.byteSize
                case "l":
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: entry.url.path)
                    field(target, into: &hasher)
                default: break
                }
            }
        } else {
            byteSize = try update(&hasher, withContentsOf: url, progress: progress)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), byteSize)
    }

    private static func field(_ value: String, into hasher: inout SHA256) {
        hasher.update(data: Data("\(value.utf8.count):\(value)".utf8))
    }

    private static func isDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private struct Entry {
        let path: String
        /// f 文件、d 文件夹、l 符号链接。
        let kind: String
        let url: URL
    }

    /// 文件夹中的全部条目，不跟随符号链接。
    private static func contents(of directory: URL) throws -> [Entry] {
        guard
            let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        else { throw StorageError.notReadable }
        let base = directory.standardizedFileURL.path.count + 1
        var entries: [Entry] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let kind = values.isSymbolicLink == true ? "l" : values.isDirectory == true ? "d" : "f"
            entries.append(Entry(path: String(url.standardizedFileURL.path.dropFirst(base)), kind: kind, url: url))
        }
        return entries
    }

    private static func update(_ hasher: inout SHA256, withContentsOf url: URL, progress: Progress?) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var byteSize: Int64 = 0
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            try FileCopier.checkCancellation(progress)
            hasher.update(data: chunk)
            byteSize += Int64(chunk.count)
            progress?.completedUnitCount += Int64(chunk.count)
        }
        return byteSize
    }
}
