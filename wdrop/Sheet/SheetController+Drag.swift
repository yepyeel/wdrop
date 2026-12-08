import AppKit
import Capture
import Core
import Storage
import SwiftUI
import UniformTypeIdentifiers

/// 拖出卡片（PRD-01 §6.4、PRD-02 §7）。用 AppKit 的拖拽会话：要交出真实的文件 URL（不用文件承诺，
/// 部分 App 和浏览器的上传框不接收），还要知道拖拽是否成功，才能移除暂存条目（ST-10）。
extension SheetController: NSDraggingSource {
    /// 按下鼠标后移动超过这个距离才算开始拖出，避免点击时误触。
    private static let dragThreshold: CGFloat = 4

    /// 在 Sheet 的本地事件监听中调用：按下时记下卡片，移动超过阈值后开始拖出；双击卡片时粘贴（SH-28）。
    /// 返回 true 表示事件已处理。
    func handleMouse(_ event: NSEvent) -> Bool {
        guard let container = panel.contentView else { return false }
        let point = container.convert(event.locationInWindow, from: nil)
        switch event.type {
        case .leftMouseDown:
            let item = cards.item(at: point)
            let hasModifiers = !event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
            // SH-28：双击和选中后按 ↩ 相同。粘贴第一次按下的卡片：单击堆时堆已经展开，第二次按下的位置上换成了子卡片
            if event.clickCount == 2, !hasModifiers, item != nil, let clickedItem {
                self.clickedItem = nil
                pendingDrag = nil
                perform(.paste([clickedItem], plainText: false))
                return true
            }
            clickedItem = event.clickCount == 1 && !hasModifiers ? item : nil
            pendingDrag = item.map { ($0, point) }
            return false
        case .leftMouseDragged:
            guard let (item, start) = pendingDrag, hypot(point.x - start.x, point.y - start.y) > Self.dragThreshold
            else { return false }
            pendingDrag = nil
            // PRD-01 §6.4：按住多选中的一张拖动时，选中的卡片一起拖出
            let items = cards.isMultipleSelection && cards.selectedIDs.contains(item.id) ? cards.selectedItems : [item]
            return beginDrag(of: items, pressed: item, from: event, in: container)
        default:
            pendingDrag = nil
            return false
        }
    }

    /// `pressed` 是按下鼠标的卡片，拖拽图像用它的截图。多选时找不到原文件的条目跳过，一个都拖不出时才提示。
    private func beginDrag(of items: [Item], pressed: Item, from event: NSEvent, in container: NSView) -> Bool {
        var writers: [any NSPasteboardWriting] = []
        var dragged: [Library.DragExport] = []
        var failure: (any Error)?
        for item in items {
            do {
                let prepared = try pasteboardWriters(for: item)
                writers += prepared.writers
                dragged.append(prepared.export)
            } catch {
                failure = failure ?? error
            }
        }
        if writers.isEmpty, let failure {
            if case StorageError.notFound = failure {
                showToast("The original file can't be found.", systemImage: "exclamationmark.triangle")
            } else {
                report(failure)
            }
            return true
        }
        let frame =
            cards.cardFrames[pressed.id]
            ?? CGRect(origin: container.convert(event.locationInWindow, from: nil), size: .zero)
        let image = Self.snapshot(of: container, in: frame)
        let draggingItems = writers.enumerated().map { index, writer in
            let draggingItem = NSDraggingItem(pasteboardWriter: writer)
            // 多个文件时叠放，稍微错开
            draggingItem.setDraggingFrame(
                frame.offsetBy(dx: CGFloat(index) * 6, dy: CGFloat(index) * 6), contents: image)
            return draggingItem
        }
        draggedItems = dragged
        quickLook.stopFollowingSelection()
        container.beginDraggingSession(with: draggingItems, event: event, source: self)
        return true
    }

    /// ST-30：引用交出原文件；ST-31：副本和剪切交出导出到 outbox 的文件（D-11）。
    /// 文字等内容交出保存的全部格式；图片同时导出一个文件，网页的上传框才能接收。
    func pasteboardWriters(for item: Item) throws
        -> (writers: [any NSPasteboardWriting], export: Library.DragExport)
    {
        if item.isFile {
            let exported = try library.prepareFileDrag(item)
            return (exported.urls.map { $0 as NSURL }, exported)
        }
        var urls: [URL] = []
        let representations = try database.representations(of: item)
        let pasteboardItem = NSPasteboardItem()
        for representation in representations where representation.itemIndex == 0 {
            pasteboardItem.setData(representation.data, forType: .init(representation.type))
        }
        if item.kind == .link {
            guard let current = try database.item(id: item.id) else { throw StorageError.notFound }
            pasteboardItem.setString(current.searchText, forType: .URL)
        }
        if item.kind == .image,
            let image = representations.first(where: { UTType($0.type)?.conforms(to: .image) == true }),
            let type = UTType(image.type)
        {
            // ST-25、D-42：剪贴板和网页图片没有原文件路径，按保存的图片格式补齐扩展名。
            let fileExtension = type.preferredFilenameExtension ?? "png"
            let title = item.isRenamed ? item.title : String(localized: "Image")
            let name =
                (title as NSString).pathExtension.lowercased() == fileExtension.lowercased()
                ? title : title + "." + fileExtension
            let url = try library.store.exportForDrag(image.data, named: name)
            pasteboardItem.setString(url.absoluteString, forType: .fileURL)
            urls.append(url)
        }
        pasteboardItem.setString(AppInfo.bundleIdentifier, forType: PasteboardWriter.sourceType)
        return ([pasteboardItem], Library.DragExport(item: item, urls: urls))
    }

    /// 拖拽时跟随鼠标的卡片截图；截不到时用通用的文档图标。
    private static func snapshot(of view: NSView, in frame: CGRect) -> NSImage {
        if frame.width > 0, let bitmap = view.bitmapImageRepForCachingDisplay(in: frame) {
            view.cacheDisplay(in: frame, to: bitmap)
            let image = NSImage(size: frame.size)
            image.addRepresentation(bitmap)
            return image
        }
        return NSWorkspace.shared.icon(for: .data)
    }

    // MARK: - NSDraggingSource

    /// 不能拖回 wdrop 自己；不能拖到废纸篓（引用交出的是用户的原文件）。引用可以由目标决定移动、拷贝或制作替身。
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        guard context == .outsideApplication, !draggedItems.isEmpty else { return [] }
        let allReferences = draggedItems.allSatisfy { $0.item.storage == .reference }
        return allReferences ? [.copy, .move, .link, .generic] : [.copy, .move, .generic]
    }

    /// D-55：卡片拖出 Sheet 时 Sheet 暂时滑下去，让出下面的窗口和 Dock。之后拖回底部也不再升起，以免挡住 Dock。
    /// 卡片的原位置已经不在屏幕上，所以取消时不再把拖拽图像飞回去，Sheet 直接升回来。
    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        guard !draggedItems.isEmpty, model.isPresented, !visibleFrame.contains(screenPoint) else { return }
        session.animatesToStartingPositionsOnCancelOrFail = false
        tuckForDrag()
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let items = draggedItems
        draggedItems = []
        if !items.isEmpty, !operation.isEmpty {
            // ST-32、D-43：松手时按住 ⌘，并且目标把文件移走了（如拖到 Finder），才算「取出」
            dragOutDidFinish(items, takesOut: operation == .move && NSEvent.modifierFlags.contains(.command))
        }
        // D-55：拖出没有完成（取消或目标不接收），或设置为拖出后不收起时，暂时让开的 Sheet 升回来
        restoreAfterDrag()
    }

    /// 拖出成功（PRD-01 §6.4）：暂存条目按「拖出后移除」处理（ST-10，可撤销）；Sheet 按「拖出后收起」处理。
    /// `takesOut` 时库中的条目被取出（ST-32）。
    func dragOutDidFinish(_ exports: [Library.DragExport], takesOut: Bool) {
        let items = exports.map(\.item)
        let defaults = UserDefaults.standard
        for item in items {
            try? database.markUsed(item.id, movesToFront: false)
        }
        if defaults.bool(forKey: Preferences.Key.sheetHidesAfterDrag) {
            hide()
        }
        if takesOut {
            actions.takeOut(exports)
        }
        let removed = items.filter { $0.zone == .shelf && $0.deletedAt == nil }.map(\.id)
        guard !removed.isEmpty, defaults.bool(forKey: Preferences.Key.shelfRemovesDraggedItems) else { return }
        do {
            let deletion = try database.deleteReversibly(removed)
            let message: LocalizedStringKey =
                removed.count == 1
                ? "Dragged out and removed from the shelf"
                : "Dragged out and removed \(removed.count) items from the shelf"
            offerUndo(message, systemImage: "tray.and.arrow.up") { [database] in
                try database.undoDeletion(deletion)
            }
        } catch {
            report(error)
        }
    }
}
