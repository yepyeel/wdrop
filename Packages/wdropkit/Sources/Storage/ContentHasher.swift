import Core
import CryptoKit
import Darwin
import Foundation

/// 内容指纹（ST-50）：文件内容的 SHA-256；文件夹和文件包（如 .app）按其中的每个路径和内容计算。
public enum ContentHasher {
    private static let chunkSize = 1_048_576

    /// 返回十六进制的指纹和总字节数。读取的字节数记到 `progress` 上，取消时抛出 `CancellationError`（ST-52）。
    public static func hash(of url: URL, progress: Progress? = nil) throws -> (hash: String, byteSize: Int64) {
        let directory = try isDirectory(url)
        return try hash(of: url, isDirectory: directory, progress: progress)
    }

    private static func hash(
        of url: URL, isDirectory directory: Bool, progress: Progress?
    ) throws -> (hash: String, byteSize: Int64) {
        var hasher = SHA256()
        var byteSize: Int64 = 0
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
                    let content = try hash(of: entry.url, isDirectory: false, progress: progress)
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
        return (ContentFingerprint.hex(hasher.finalize()), byteSize)
    }

    private static func field(_ value: String, into hasher: inout SHA256) {
        var length = value.utf8.count
        var prefix = [UInt8](repeating: 0, count: 22)
        var cursor = prefix.count - 1
        prefix[cursor] = UInt8(ascii: ":")
        repeat {
            cursor -= 1
            prefix[cursor] = UInt8(ascii: "0") + UInt8(length % 10)
            length /= 10
        } while length > 0
        prefix.withUnsafeBytes { raw in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[cursor...]))
        }
        let hashedDirect = value.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
            return true
        }
        if hashedDirect != true {
            hasher.update(data: Data(value.utf8))
        }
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
        let fd = handle.fileDescriptor
        var info = stat()
        let bufferSize: Int
        if fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 {
            bufferSize = min(chunkSize, max(Int(info.st_size), 4_096))
        } else {
            bufferSize = chunkSize
        }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 64)
        defer { buffer.deallocate() }
        var byteSize: Int64 = 0
        while true {
            let readCount = Darwin.read(fd, buffer, bufferSize)
            if readCount > 0 {
                try FileCopier.checkCancellation(progress)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: readCount))
                byteSize += Int64(readCount)
                progress?.completedUnitCount += Int64(readCount)
            } else if readCount == 0 {
                break
            } else {
                let code = errno
                if code == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        return byteSize
    }
}
