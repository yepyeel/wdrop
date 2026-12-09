import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// CB-05：捕获和文件堆成员变更共用指纹编码，保持与已有剪贴板记录兼容。
public enum ContentFingerprint {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// 零格式化开销的小写 64 字符十六进制编码，替代 32 次 `String(format:)`。
    public static func hex(_ digest: SHA256.Digest) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func hash(_ formats: [Representation.Content]) -> String {
        var hasher = SHA256()
        var header: [UInt8] = []
        header.reserveCapacity(64)
        for format in formats {
            header.removeAll(keepingCapacity: true)
            header.append(contentsOf: String(format.itemIndex).utf8)
            header.append(0)
            header.append(contentsOf: format.type.utf8)
            header.append(0)
            header.append(contentsOf: String(format.data.count).utf8)
            header.append(0)
            hasher.update(data: header)
            hasher.update(data: format.data)
        }
        return hex(hasher.finalize())
    }

    public static func hash(filePaths: [String]) -> String {
        // 避免先 joined 再整段复制为 Data：按相同 UTF-8 字节流直接增量喂给 SHA-256。
        let newlineCount = max(0, filePaths.count - 1)
        let totalBytes = filePaths.reduce(newlineCount) { $0 + $1.utf8.count }
        var hasher = SHA256()
        var header: [UInt8] = []
        header.reserveCapacity(48)
        header.append(UInt8(ascii: "0"))
        header.append(0)
        header.append(contentsOf: UTType.fileURL.identifier.utf8)
        header.append(0)
        header.append(contentsOf: String(totalBytes).utf8)
        header.append(0)
        hasher.update(data: header)
        let newline: [UInt8] = [0x0A]
        for (index, path) in filePaths.enumerated() {
            if index > 0 { hasher.update(data: newline) }
            var copy = path
            copy.withUTF8 { buffer in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
            }
        }
        return hex(hasher.finalize())
    }
}
