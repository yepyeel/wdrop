import Foundation

/// wdrop 数据目录的布局，见 architecture.md「数据目录」。
public struct AppPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// 默认位置：`~/Library/Application Support/wdrop/`（不开沙盒，D-16）。开发版和测试版各用自己的目录（D-69）：
    /// 目录名是 Info.plist 中 `WdropDataDirectory` 的值，也就是产品名；不在 App 中运行时用正式版的目录名。
    public static var standard: AppPaths {
        let name = Bundle.main.object(forInfoDictionaryKey: "WdropDataDirectory") as? String ?? "wdrop"
        return AppPaths(root: .applicationSupportDirectory.appending(path: name, directoryHint: .isDirectory))
    }

    /// 数据库文件（WAL 模式）。
    public var database: URL { root.appending(path: "wdrop.sqlite") }

    /// 副本和剪切条目的内容，按 SHA-256 存放（ST-50）。
    public var blobs: URL { root.appending(path: "blobs", directoryHint: .isDirectory) }

    /// 缩略图缓存，可随时重建。
    public var thumbnails: URL { root.appending(path: "thumbnails", directoryHint: .isDirectory) }

    /// 剪贴板保存拥堵时的临时记录，成功保存或按保留规则过期后删除（CB-17）。
    public var clipboardPending: URL { root.appending(path: "clipboard-pending", directoryHint: .isDirectory) }

    /// 拖出时生成的导出文件，超过 24 小时自动清理（ST-31）。
    public var outbox: URL { root.appending(path: "outbox", directoryHint: .isDirectory) }

    /// 数据库迁移前的备份（UP-07）。只在需要时创建。
    public var backups: URL { root.appending(path: "backups", directoryHint: .isDirectory) }

    /// 调试版中表结构和代码不一致时，原来的数据库和内容库移到这里，不清空（D-12）。只在需要时创建。
    public var setAside: URL { root.appending(path: "SetAside", directoryHint: .isDirectory) }

    /// 正在移到一旁的标记，内容是 `setAside` 中目标文件夹的名称。中途失败或退出时留着，下次打开库之前先移完。
    public var setAsideMarker: URL { setAside.appending(path: ".in-progress") }

    /// 创建所有目录；已经存在的目录保持不变。
    public func createDirectories() throws {
        for directory in [root, blobs, thumbnails, outbox] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
