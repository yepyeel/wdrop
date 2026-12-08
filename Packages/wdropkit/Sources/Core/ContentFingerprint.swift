import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// CB-05：捕获和文件堆成员变更共用指纹编码，保持与已有剪贴板记录兼容。
public enum ContentFingerprint {
    public static func hash(_ formats: [Representation.Content]) -> String {
        var hasher = SHA256()
        for format in formats {
            hasher.update(data: Data("\(format.itemIndex)\u{0}\(format.type)\u{0}\(format.data.count)\u{0}".utf8))
            hasher.update(data: format.data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func hash(filePaths: [String]) -> String {
        hash([.init(itemIndex: 0, type: UTType.fileURL.identifier, data: Data(filePaths.joined(separator: "\n").utf8))])
    }
}
