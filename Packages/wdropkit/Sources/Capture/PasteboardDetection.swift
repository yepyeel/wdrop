import AppKit
import UniformTypeIdentifiers

/// 不读取剪贴板内容、只探测内容的类型（CB-14）。系统不会因此提示用户。
///
/// AppKit 把这组接口标为 `NS_REFINED_FOR_SWIFT`，但当前 SDK 没有提供对应的 Swift 版本，
/// 只能调用带双下划线的原始名称。集中放在这里，SDK 提供正式的 Swift 接口后只改这一处。
/// 这组接口从 macOS 15.4 起才有，更早的系统由调用方跳过。
@available(macOS 15.4, *)
public enum PasteboardDetection {
    /// 剪贴板中第一个条目的内容类型。
    public static func contentType(of pasteboard: NSPasteboard) async throws -> UTType? {
        try await withCheckedThrowingContinuation { continuation in
            pasteboard.__detectMetadata(forTypes: [.__contentType]) { metadata, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: metadata?[.__contentType] as? UTType)
                }
            }
        }
    }

    /// 剪贴板中第一个条目是否像一个网址（用于判定 `link` 类型，PRD-00 §8.3）。
    public static func isProbableWebURL(_ pasteboard: NSPasteboard) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            pasteboard.__detectPatterns(forPatterns: [.__probableWebURL]) { patterns, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: patterns?.contains(.__probableWebURL) ?? false)
                }
            }
        }
    }
}
