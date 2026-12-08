import Core
import Foundation

extension Library {
    /// ST-32、D-43：记录每张卡片实际交出的 URL，以及拖出时完整的文件清单。
    /// 目标 App 可以只接收部分文件，不能用整个会话的 `.move` 代替逐项确认。
    public struct DragExport: Sendable {
        public let item: Item
        public let urls: [URL]
        let files: [Item]

        /// 剪贴板内容：图片导出的文件也需要确认已移走；没有文件 URL 的文字不能「取出」。
        public init(item: Item, urls: [URL]) {
            self.init(item: item, urls: urls, files: [item])
        }

        init(item: Item, urls: [URL], files: [Item]) {
            self.item = item
            self.urls = urls
            self.files = files
        }
    }

    /// ST-30、ST-31：准备真实文件的拖出，并保留跳过文件的记录，防止把不完整的堆当作全部交付。
    public func prepareFileDrag(_ item: Item) throws -> DragExport {
        let files = try files(in: item)
        let urls = try files.compactMap { file -> URL? in
            if file.storage == .reference {
                return currentURL(of: file).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            }
            guard let hash = file.blobHash else { return nil }
            return try store.exportForDrag(hash, named: file.exportName)
        }
        guard !urls.isEmpty else { throw StorageError.notFound }
        return DragExport(item: item, urls: urls, files: files)
    }

    /// ST-32、D-12：调用方已确认松手时按住 ⌘ 且结果为移动。只删除全部文件已经移走的库条目。
    /// 堆中有文件未导出或未被接收时保留整个堆；查不到磁盘、权限不足或内容已变化时也保留。
    @discardableResult
    public func takeOut(_ exports: [DragExport]) throws -> [Item.ID] {
        guard isStorageAvailable else { throw StorageError.databaseUnavailable }
        return try store.withExclusiveAccess {
            var ids: [Item.ID] = []
            for exported in exports {
                guard exported.item.zone == .library, exported.item.deletedAt == nil,
                    !exported.urls.isEmpty, exported.urls.count == exported.files.count,
                    exported.urls.allSatisfy(Self.wasMoved),
                    let current = try database.item(id: exported.item.id),
                    current.zone == .library, current.deletedAt == nil,
                    current.isStack == exported.item.isStack
                else { continue }
                let currentFiles = try files(in: current)
                guard currentFiles.count == exported.files.count,
                    zip(currentFiles, exported.files).allSatisfy({ current, original in
                        current.id == original.id && current.storage == original.storage
                            && current.blobHash == original.blobHash
                            && current.lastKnownPath == original.lastKnownPath
                    })
                else { continue }
                ids.append(current.id)
            }
            try database.deletePermanently(ids)
            return ids
        }
    }

    private static func wasMoved(_ url: URL) -> Bool {
        let manager = FileManager.default
        // outbox 到期清理会连导出目录一起删除；这不能被误判成目标 App 收到了文件。
        guard let parent = try? manager.attributesOfItem(atPath: url.deletingLastPathComponent().path),
            parent[.type] as? FileAttributeType == .typeDirectory
        else { return false }
        do {
            _ = try manager.attributesOfItem(atPath: url.path)
            return false
        } catch let error as CocoaError {
            return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        } catch {
            return false
        }
    }
}
