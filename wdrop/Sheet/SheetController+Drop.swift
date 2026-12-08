import AppKit
import Capture
import Core
import Storage
import SwiftUI
import UniformTypeIdentifiers

/// 拖入（PRD-01 §7、PRD-02 §4）：晃动唤出或拖拽进入 Sheet 时切换为投放态，松手后按目标和修饰键放入暂存或库。
extension SheetController {
    func installDropHandling(on container: SheetContainerView) {
        container.onDragEntered = { [weak self] info in self?.dragEntered(info) ?? false }
        container.onDragUpdated = { [weak self] info, location in self?.dragUpdated(info, at: location) ?? [] }
        container.onDragExited = { [weak self] in self?.dragExited() }
        container.onPerformDrop = { [weak self] info, location in self?.performDrop(info, at: location) ?? false }
    }

    /// 拖拽进入 Sheet：切换为投放态。wdrop 自己拖出的卡片不能再放回 Sheet。
    private func dragEntered(_ info: NSDraggingInfo) -> Bool {
        guard isShown, info.draggingSource == nil, let content = Self.content(of: info.draggingPasteboard) else {
            return false
        }
        quickLook.stopFollowingSelection()
        // PRD-01 §8：卡片区淡出，投放目标从中间展开
        withAnimation(.spring(duration: 0.3, bounce: 0.2)) {
            drop.begin(content, sourceAppName: NSWorkspace.shared.frontmostApplication?.localizedName)
        }
        return true
    }

    /// 拖拽离开 Sheet。晃动唤出的投放态保持到拖拽结束（D-62），移回来时不用再切换一次；其他情况回到卡片。
    private func dragExited() {
        if isShownForDrop {
            drop.clearTarget()
        } else {
            endDropMode()
        }
    }

    /// SH-03：鼠标还没有进入 Sheet，系统不会替我们筛选拖拽内容，所以先看 Sheet 接不接收。
    static func droppableContent(of pasteboard: NSPasteboard) -> DropModel.Content? {
        guard pasteboard.availableType(from: SheetContainerView.draggedTypes) != nil else { return nil }
        return content(of: pasteboard)
    }

    /// SH-47：拖入的是什么。其他 App 承诺提供的文件（如邮件附件、网页图片）没有原文件，一律保存副本（SH-42）。
    static func content(of pasteboard: NSPasteboard) -> DropModel.Content? {
        let items = pasteboard.pasteboardItems ?? []
        let fileCount = items.filter { $0.types.contains(.fileURL) }.count
        if fileCount > 0 {
            return .files(count: fileCount)
        }
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) ?? []
        if !promises.isEmpty {
            return .promisedFiles(count: promises.count)
        }
        if items.contains(where: { $0.types.contains { UTType($0.rawValue)?.conforms(to: .image) == true } }) {
            return .image
        }
        return items.isEmpty ? nil : .text
    }

    /// 鼠标移动或修饰键变化：更新悬停的目标和存储方式，返回系统拖拽角标（ST-04）。
    private func dragUpdated(_ info: NSDraggingInfo, at location: CGPoint) -> NSDragOperation {
        drop.update(at: location, modifiers: NSEvent.modifierFlags)
        return Self.allowed(drop.operation, by: info)
    }

    /// 拖拽来源不允许这种操作时（如只允许拷贝），改用它允许的角标。
    private static func allowed(_ operation: NSDragOperation, by info: NSDraggingInfo) -> NSDragOperation {
        let allowed = info.draggingSourceOperationMask
        if operation.isEmpty || allowed.contains(operation) {
            return operation
        }
        return allowed.contains(.copy) ? .copy : .generic
    }

    // MARK: - 菜单栏图标（ST-07）

    /// ST-07：拖到菜单栏图标上时的角标：按「放入暂存」和修饰键决定存储方式（PRD-02 §4）。wdrop 自己拖出的卡片不接收。
    func statusItemDragOperation(_ info: NSDraggingInfo) -> NSDragOperation {
        guard info.draggingSource == nil, let content = Self.content(of: info.draggingPasteboard) else { return [] }
        let storage = DropModel.storage(for: .shelf, modifiers: NSEvent.modifierFlags, content: content)
        return Self.allowed(DropModel.operation(for: storage), by: info)
    }

    /// ST-07：在菜单栏图标上松手：和投放到「放入暂存」相同，剪切的文件放进库（D-09）。
    func receiveStatusItemDrop(_ info: NSDraggingInfo) -> Bool {
        guard info.draggingSource == nil, let content = Self.content(of: info.draggingPasteboard) else { return false }
        let storage = DropModel.storage(for: .shelf, modifiers: NSEvent.modifierFlags, content: content)
        let destination = Destination(
            zone: DropModel.zone(for: .shelf, storage: storage), presentationGeneration: presentationGeneration)
        return receive(info.draggingPasteboard, content: content, to: destination, as: storage)
    }

    /// ST-06：Finder 服务使用目标的默认方式，不读取拖拽修饰键：暂存为引用，库为副本（D-09）。
    /// 冷启动时前台 App 可能已经变化，来源仍记为 Finder；大文件询问、进度、取消和结果提示沿用拖入流程。
    func receiveFinderFiles(_ urls: [URL], to zone: Zone) async {
        let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        let destination = Destination(zone: zone, presentationGeneration: presentationGeneration)
        await addFiles(urls, to: destination, as: zone == .shelf ? .reference : .copy, from: finder)
    }

    private func endDropMode() {
        withAnimation(.easeOut(duration: 0.2)) {
            drop.end()
        }
    }

    /// 松手：立即读出拖拽剪贴板中的内容（返回后拖拽就结束了），再在后台放进暂存或库。
    private func performDrop(_ info: NSDraggingInfo, at location: CGPoint) -> Bool {
        drop.update(at: location, modifiers: NSEvent.modifierFlags)
        defer { endDropMode() }
        guard let session = drop.session, let target = session.target, let storage = drop.storage else {
            return false
        }
        let zone = DropModel.zone(for: target, storage: storage)
        // SH-44：投放到集合上时，钉住到库并加入这个集合
        var collection: ItemCollection?
        if case .collection(let id) = target {
            collection = collections.collection(id: id)
        }
        let destination = Destination(
            zone: zone, collection: collection, presentationGeneration: presentationGeneration,
            revealsAfterHiding: true)
        guard receive(info.draggingPasteboard, content: session.content, to: destination, as: storage) else {
            return false
        }
        didDropSinceShown = true
        return true
    }

    /// 立即读出拖拽剪贴板中的内容（返回后拖拽就结束了），再在后台放进暂存或库。读不出内容时返回 false。
    private func receive(
        _ pasteboard: NSPasteboard, content: DropModel.Content, to destination: Destination, as storage: StorageMode
    ) -> Bool {
        let source = NSWorkspace.shared.frontmostApplication
        switch content {
        case .files:
            let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            Task { await addFiles(urls as? [URL] ?? [], to: destination, as: storage, from: source) }
        case .promisedFiles:
            let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self])
            Task { await receive(receivers as? [NSFilePromiseReceiver] ?? [], to: destination, from: source) }
        case .image, .text:
            // 拖拽是用户主动的操作，不按忽略的 App 过滤；大小上限沿用剪贴板的设置（CB-06）
            var policy = ClipboardPolicy(userDefaults: .standard)
            policy.ignoredApps = []
            policy.recordsAutoGenerated = true
            guard
                case .snapshot(let snapshot) = ClipboardSnapshot.read(
                    from: pasteboard, policy: policy, ownBundleID: AppInfo.bundleIdentifier, sourceApp: source)
            else { return false }
            Task { await addContent(snapshot, to: destination) }
        }
        return true
    }

    // MARK: - 放进来

    /// 放到哪里：区域，以及 SH-44 中投放的集合。
    private struct Destination {
        var zone: Zone
        var collection: ItemCollection? = nil
        /// SH-46：所有入口都记住开始接收时的窗口状态，迟到结果不能改动后来打开的界面。
        var presentationGeneration: Int
        /// 仅 Sheet 内的投放允许在本次收起后补上定位，菜单栏和 Finder 导入不改变隐藏的浏览状态。
        var revealsAfterHiding = false
    }

    private func addFiles(
        _ urls: [URL], to destination: Destination, as storage: StorageMode, from source: NSRunningApplication?
    ) async {
        let zone = destination.zone
        guard !urls.isEmpty else { return }
        var storage = storage
        if storage == .moved {
            guard await actions.explainCutIfNeeded() else { return }
        }
        // ST-21、PRD-02 §14：拖到「钉住到库」上的大文件，无法克隆时先询问
        if storage == .copy, zone == .library {
            let threshold =
                Int64(UserDefaults.standard.integer(forKey: Preferences.Key.largeFileThresholdMB)) * 1_048_576
            if let size = library.sizeNeedingConfirmation(for: urls, threshold: threshold) {
                switch await askToCopyLargeFiles(named: urls[0].lastPathComponent, count: urls.count, size: size) {
                case .confirm: storage = .copy
                case .alternate: storage = .reference
                case .cancel: return
                }
            }
        }
        let library = library
        let sourceApp = source?.bundleIdentifier
        let sourceAppName = source?.localizedName
        do {
            let item = try await withProgress(
                Self.progressTitle(for: urls, as: storage), systemImage: storage == .moved ? "scissors" : "doc.on.doc"
            ) { [storage] progress in
                try library.addFiles(
                    urls, to: zone, as: storage, sourceApp: sourceApp, sourceAppName: sourceAppName,
                    progress: progress)
            }
            didAdd(item, count: urls.count, to: destination)
        } catch {
            report(error)
        }
    }

    /// ST-52：进度提示的标题。引用不复制内容，很快就完成，不会显示出来。
    private static func progressTitle(for urls: [URL], as storage: StorageMode) -> LocalizedStringKey {
        let count = urls.count
        let name = urls.first?.lastPathComponent ?? ""
        switch (storage, count) {
        case (.moved, 1): return "Moving “\(name)” into the library"
        case (.moved, _): return "Moving ^[\(count) file](inflect: true) into the library"
        case (_, 1): return "Copying “\(name)”"
        default: return "Copying ^[\(count) file](inflect: true)"
        }
    }

    /// 其他 App 承诺提供的文件：先接收到临时目录，再复制进 wdrop。
    private func receive(
        _ receivers: [NSFilePromiseReceiver], to destination: Destination, from source: NSRunningApplication?
    ) async {
        let directory = URL.temporaryDirectory.appending(
            path: "wdrop-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            report(error)
            return
        }
        var urls: [URL] = []
        for receiver in receivers {
            urls += await Self.receivePromisedFiles(from: receiver, to: directory)
        }
        guard !urls.isEmpty else {
            showToast("The other app didn't provide the files.", systemImage: "exclamationmark.triangle")
            return
        }
        await addFiles(urls, to: destination, as: .copy, from: source)
    }

    private static func receivePromisedFiles(from receiver: NSFilePromiseReceiver, to directory: URL) async -> [URL] {
        let expected = max(1, receiver.fileTypes.count)
        return await withCheckedContinuation { continuation in
            var received: [URL] = []
            var finished = 0
            receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: .main) { url, error in
                MainActor.assumeIsolated {
                    finished += 1
                    if error == nil {
                        received.append(url)
                    }
                    if finished == expected {
                        continuation.resume(returning: received)
                    }
                }
            }
        }
    }

    /// 文字、网页图片等没有原文件的内容，像剪贴板条目一样保存全部格式，存储方式固定为副本（SH-42）。
    private func addContent(_ snapshot: ClipboardSnapshot, to destination: Destination) async {
        let database = database
        let zone = destination.zone
        do {
            let item = try await inBackground { () -> Item? in
                guard var entry = ClipboardEntry(snapshot) else { return nil }
                entry.item.zone = zone
                return try database.insert(entry.item, representations: entry.representations)
            }
            if let item {
                didAdd(item, count: 1, to: destination)
            }
        } catch {
            report(error)
        }
    }

    private func askToCopyLargeFiles(named name: String, count: Int, size: Int64) async
        -> ConfirmationController.Choice
    {
        let sizeText = size.formatted(.byteCount(style: .file))
        let title: LocalizedStringKey = count == 1 ? "“\(name)” is \(sizeText)" : "These \(count) files are \(sizeText)"
        return await withConfirmation {
            await confirmation.choose(
                .init(
                    systemImage: "doc.on.doc",
                    title: title,
                    message:
                        "Copy it into the library? Keeping a reference uses no space, but the item won't open if the original is deleted or its disk is disconnected.",
                    confirmTitle: "Copy (\(sizeText))",
                    alternateTitle: "Keep Reference"),
                on: panel.screen)
        }
    }

    /// SH-45：投放完成后显示结果，剪切附带「撤销」（等同于放回原处）。SH-46：回到普通状态并定位到新条目。
    /// SH-44：投放到集合上时加入集合，显示集合中的条目。
    private func didAdd(_ item: Item, count: Int, to destination: Destination) {
        let collection = destination.collection
        if let collection {
            do {
                try database.addItems([item.id], to: collection.id)
            } catch {
                report(error)
            }
        }
        switch (item.storage, item.zone, collection) {
        case (.moved, _, _):
            actions.offerPutBack(item, message: "Moved ^[\(count) file](inflect: true) into the library")
        case (_, .shelf, _):
            showToast("Added ^[\(count) item](inflect: true) to the shelf", systemImage: "tray.and.arrow.down")
        case (_, _, let collection?):
            showToast("Pinned ^[\(count) item](inflect: true) to “\(collection.name)”", systemImage: "folder")
        default:
            showToast("Pinned ^[\(count) item](inflect: true) to the library", systemImage: "pin")
        }
        // SH-46：无论当前显示还是隐藏，都必须属于开始接收时的那次打开。
        // 保存和成功提示照常完成，但旧任务不能覆盖重新打开后的搜索、筛选和集合。
        let completedInSamePresentation = isShown && presentationGeneration == destination.presentationGeneration
        let completedAfterHiding =
            !isShown && destination.revealsAfterHiding
            && presentationGeneration == destination.presentationGeneration + 1
        guard completedInSamePresentation || completedAfterHiding else { return }
        // SH-46：成功投放要显示新条目，不能沿用重开时保留的搜索、筛选或旧库视图（SH-11）。
        model.collapseSearch()
        cards.filterSelection = .init()
        if let collection {
            model.showLibrary(.collection(collection.id))
        } else if item.zone == .shelf {
            model.select(.shelf)
        } else {
            model.showLibrary(.all)
        }
        if !isShown {
            // SH-09：hide 已记下旧标签，补记投放目标；默认打开剪贴板的设置仍由 defaultTab 决定。
            UserDefaults.standard.set(model.tab.rawValue, forKey: Preferences.Key.sheetLastTab)
        }
    }
}
