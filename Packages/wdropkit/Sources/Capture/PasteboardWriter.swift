import AppKit
import Core

/// 写入系统剪贴板（CB-07、CB-21）。
public enum PasteboardWriter {
    /// nspasteboard.org 约定的来源类型，值为写入方 App 的 Bundle ID。
    /// wdrop 写入时带上它，剪贴板记录据此忽略 wdrop 自己写入的内容（CB-07）。
    public static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")

    /// 用纯文本替换剪贴板的内容。
    public static func writeString(_ string: String, to pasteboard: NSPasteboard, sourceBundleID: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        pasteboard.setString(sourceBundleID, forType: sourceType)
    }

    /// 把条目保存的全部格式写回剪贴板（CB-03、CB-21）：每一项的格式保持原来的顺序。
    public static func write(
        _ representations: [Representation.Content], to pasteboard: NSPasteboard, sourceBundleID: String
    ) {
        let items: [NSPasteboardItem]
        if representations.allSatisfy({ $0.itemIndex == 0 }) {
            if representations.isEmpty {
                items = []
            } else {
                let item = NSPasteboardItem()
                for representation in representations {
                    item.setData(representation.data, forType: .init(representation.type))
                }
                items = [item]
            }
        } else {
            let grouped = Dictionary(grouping: representations, by: \.itemIndex)
            items = grouped.keys.sorted().map { index in
                let item = NSPasteboardItem()
                for representation in grouped[index] ?? [] {
                    item.setData(representation.data, forType: .init(representation.type))
                }
                return item
            }
        }
        items.first?.setString(sourceBundleID, forType: sourceType)
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }

    /// 把文件写入剪贴板（ST-33）：Finder、聊天工具等可以直接粘贴文件。
    public static func writeFiles(_ urls: [URL], to pasteboard: NSPasteboard, sourceBundleID: String) {
        let items = urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        items.first?.setString(sourceBundleID, forType: sourceType)
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }

    /// 剪贴板当前的内容是否由指定的 App 写入（CB-07）。
    public static func isWritten(by bundleID: String, in pasteboard: NSPasteboard) -> Bool {
        pasteboard.string(forType: sourceType) == bundleID
    }
}
