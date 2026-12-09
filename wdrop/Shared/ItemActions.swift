import AppKit
import Capture
import Classification
import Core
import OSLog
import Storage
import SwiftUI

/// 对条目的操作（PRD-01 §6、§9，PRD-02 §3、§7、§8，PRD-04 §6），Sheet 和管理窗口共用。
///
/// 提示显示在哪里、弹出确认卡片和文件选择面板时怎么处理，由操作所在的界面（`Host`）决定。
/// 粘贴、查看和文本变换由操作所在的界面处理。
final class ItemActions {
    /// 操作所在的界面：Sheet 或管理窗口。
    protocol Host: AnyObject {
        /// 确认卡片显示在哪块屏幕。
        var screen: NSScreen? { get }
        func showToast(_ message: LocalizedStringKey, systemImage: String, action: ToastController.Action?)
        /// 弹出确认卡片期间的处理，如 Sheet 不因失去 key 状态而收起，结束后重新接收键盘输入。
        func withConfirmation<T>(_ body: () async -> T) async -> T
        /// 编辑卡片（ST-26、ST-27）开着期间的处理。卡片可以一直开着（D-89），不能像确认卡片那样挡住 Sheet 收起；
        /// 结束后宿主重新接收键盘输入。
        func withTextEntry<T>(_ body: () async -> T) async -> T
        /// 显示文件选择面板等会激活 wdrop 的模态窗口。
        func runModal<T>(_ body: () -> T) -> T
        /// 文件交给其他 App 打开、或在 Finder 中显示之后，如收起 Sheet。
        func didHandOff()
    }

    /// 粘贴或复制时写入剪贴板的内容。
    enum Content {
        /// 条目保存的全部格式（CB-03）。
        case representations([Representation.Content])
        /// 文件（ST-33）：引用是原文件，副本和剪切是导出到 outbox 的文件（D-11）。
        case files([URL])
        /// 纯文本（CB-22）。
        case text(String)

        func write(to pasteboard: NSPasteboard) {
            let source = AppInfo.bundleIdentifier
            switch self {
            case .representations(let contents):
                PasteboardWriter.write(contents, to: pasteboard, sourceBundleID: source)
            case .files(let urls): PasteboardWriter.writeFiles(urls, to: pasteboard, sourceBundleID: source)
            case .text(let text): PasteboardWriter.writeString(text, to: pasteboard, sourceBundleID: source)
            }
        }
    }

    let library: Library
    var database: AppDatabase { library.database }
    let confirmation: ConfirmationController
    /// ST-52：复制大文件时的进度和「取消」。
    let progressToast: ProgressToastController
    let pasteboard: NSPasteboard
    weak var host: (any Host)?
    /// ST-26、ST-27、D-89：两个入口共用同一张卡片，用到时才创建。
    private lazy var textEntry = TextEntryController.shared
    /// 删除、钉住后可以撤销（⌘Z 或提示中的「撤销」按钮），只保留最近一次。
    var undoAction: (() -> Void)?
    private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Actions")

    init(
        library: Library, confirmation: ConfirmationController, progressToast: ProgressToastController,
        pasteboard: NSPasteboard = .general
    ) {
        self.library = library
        self.confirmation = confirmation
        self.progressToast = progressToast
        self.pasteboard = pasteboard
    }

    /// 执行 Sheet 和管理窗口共用的操作。
    func perform(_ command: ItemCommand) {
        do {
            switch command {
            case .copy(let items): try copy(items)
            case .pin(let items): pin(items)
            case .delete(let items): try delete(items)
            case .restore(let items): try restore(items)
            case .open(let item): try open(item)
            case .revealInFinder(let item): reveal(item)
            case .convertToCopy(let item): convertToCopy(item)
            case .moveIntoLibrary(let item): moveIntoLibrary(item)
            case .putBack(let item): putBack(item)
            case .export(let item): export(item)
            case .relocate(let item): relocate(item)
            case .recategorize(let items): Task { await recategorize(items) }
            case .setCategory(let items, let category): try database.setCategory(category, for: items.map(\.id))
            case .setSensitive(let item, let isSensitive):
                try database.setSensitive(isSensitive, for: [item.id])
                if isSensitive, library.isStorageAvailable {
                    let paths = library.store.paths
                    let db = database
                    Task.detached(priority: .utility) {
                        await PreviewLoader.reconcileDiskThumbnails(in: paths, database: db)
                    }
                }
            case .addToCollection(let items, let collection): addToCollection(items, collection)
            case .addToNewCollection(let items): Task { await addToNewCollection(items) }
            case .removeFromCollection(let items, let collection): try removeFromCollection(items, collection)
            case .rename(let item): Task { await rename(item) }
            case .edit(let item): Task { await edit(item) }
            case .newText(let collection): Task { await newText(in: collection) }
            case .newCollection: Task { await createCollection() }
            case .editCollection(let collection): Task { await edit(collection) }
            case .deleteCollection(let collection): Task { await delete(collection) }
            case .copyPath(let items): try copyPath(items)
            case .paste, .quickLook, .transformText: break
            }
        } catch StorageError.notFound {
            showToast("The original file can't be found.", systemImage: "exclamationmark.triangle")
        } catch {
            report(error)
        }
    }

    /// JV-21：读取当前成员和手动状态，不能根据菜单打开时的快照跳过确认。
    private func recategorize(_ items: [Item]) async {
        guard UserDefaults.standard.bool(forKey: Preferences.Key.classificationEnabled) else { return }
        // D-46：读取、确认和写入期间关闭了开关或分类范围时放弃入队，关闭撤回的请求不能再写回来
        let epoch = ClassificationPreferences.requestEpoch()
        do {
            let database = database
            let ids = items.map(\.id)
            let zones = ClassificationPreferences().zones
            let ignoredApps = ClipboardPolicy(userDefaults: .standard).ignoredApps
            let candidates = try await inBackground {
                try database.classificationCandidates(
                    zones: zones, ignoredApps: ignoredApps,
                    reclassify: true, ids: ids, includeManual: true)
            }
            guard UserDefaults.standard.bool(forKey: Preferences.Key.classificationEnabled) else { return }
            let includesManual: Bool
            if candidates.contains(where: { $0.categorySource == .manual }) {
                // 同时选中了其他条目时，可以只跳过手动分类，取消不会连其他条目一起放弃
                let hasOthers = candidates.contains { $0.categorySource != .manual }
                let choice = await withConfirmation {
                    await confirmation.choose(
                        .init(
                            systemImage: "tag",
                            title: "Replace Manual Categories?",
                            message: "These items include categories you set yourself. New results will replace them.",
                            confirmTitle: "Recategorize",
                            alternateTitle: hasOthers ? "Skip Manual Categories" : nil), on: host?.screen)
                }
                switch choice {
                case .confirm: includesManual = true
                case .alternate: includesManual = false
                case .cancel: return
                }
            } else {
                includesManual = false
            }
            guard UserDefaults.standard.bool(forKey: Preferences.Key.classificationEnabled) else { return }
            // 读取和确认期间设置可能变化，写入前取最新范围和忽略列表。
            let currentZones = ClassificationPreferences().zones
            let currentIgnoredApps = ClipboardPolicy(userDefaults: .standard).ignoredApps
            let count = try await inBackground {
                try database.enqueueClassification(
                    zones: currentZones, ignoredApps: currentIgnoredApps,
                    reclassify: true, ids: candidates.map(\.id), includeManual: includesManual,
                    isCurrent: { ClassificationPreferences.requestEpoch() == epoch })
            }
            showToast("Queued \(count) items")
        } catch { report(error) }
    }

    func showToast(
        _ message: LocalizedStringKey, systemImage: String = "checkmark", action: ToastController.Action? = nil
    ) {
        host?.showToast(message, systemImage: systemImage, action: action)
    }

    func report(_ error: any Error, undo: (() throws -> Void)? = nil) {
        // ST-24、ST-52：失败或取消的那一项已经回滚，批次中先前成功的操作仍可撤销。
        let cancelled = error is CancellationError
        let message: LocalizedStringKey = cancelled ? "Cancelled" : Self.message(for: error)
        let image = cancelled ? "xmark.circle" : "exclamationmark.triangle"
        if !cancelled {
            logger.error("command failed: \(error.localizedDescription, privacy: .public)")
        }
        if let undo {
            offerUndo(message, systemImage: image, undo: undo)
        } else {
            showToast(message, systemImage: image)
        }
    }

    /// 存储操作失败的原因（PRD-02 §9 第 6 步：提示失败原因）。
    static func message(for error: any Error) -> LocalizedStringKey {
        switch error as? StorageError {
        case .databaseUnavailable: "wdrop couldn't open its database"
        case .notFound: "The original file can't be found."
        case .notReadable: "wdrop doesn't have permission to read this file."
        case .protectedLocation: "Files in system folders can't be moved."
        case .insideLibrary: "This file is already in wdrop."
        case .parentNotWritable: "wdrop can't remove the file from its folder."
        case .notEnoughSpace: "There isn't enough disk space."
        case .verificationFailed: "The copy didn't match the original. Nothing was changed."
        case .destinationUnavailable: "The original disk isn't connected."
        case nil: "Something went wrong. Please try again."
        }
    }

    /// 复制、剪切、计算指纹会读取文件内容，在后台进行（PRD-00 §13）。
    func inBackground<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    /// ST-52：会复制文件的操作在后台进行，超过半秒时显示进度和「取消」。取消时 `work` 抛出 `CancellationError`。
    func withProgress<T: Sendable>(
        _ title: LocalizedStringKey, systemImage: String, _ work: @escaping @Sendable (Progress) throws -> T
    ) async throws -> T {
        try await progressToast.run(title, systemImage: systemImage, work)
    }

    func withConfirmation<T>(_ body: () async -> T) async -> T {
        guard let host else { return await body() }
        return await host.withConfirmation(body)
    }

    private func withTextEntry<T>(_ body: () async -> T) async -> T {
        guard let host else { return await body() }
        return await host.withTextEntry(body)
    }

    /// 显示带「撤销」按钮的提示；在 Sheet 中按 ⌘Z 也能撤销。
    func offerUndo(
        _ message: LocalizedStringKey, systemImage: String, undo: @escaping () throws -> Void
    ) {
        let action = { [weak self] in
            do {
                try undo()
            } catch {
                self?.report(error)
            }
        }
        undoAction = action
        showToast(
            message, systemImage: systemImage,
            action: .init(title: "Undo") { [weak self] in
                self?.undoAction = nil
                action()
            })
    }

    // MARK: - 复制

    private func copy(_ items: [Item]) throws {
        let items = try current(items)
        guard !items.isEmpty else { return }
        let (content, copied) = try content(of: items, plainText: false)
        content.write(to: pasteboard)
        let now = Date.now
        try database.markUsed(copied.map { ($0.id, now) }, movesToFront: false)
        if copied.count < items.count {
            showToast(
                "Copied text only · skipped ^[\(items.count - copied.count) item](inflect: true)",
                systemImage: "text.alignleft")
        } else {
            showToast("Copied to the clipboard", systemImage: "doc.on.clipboard")
        }
    }

    /// ST-35、D-42：复制引用的文件现在的路径，多个文件每行一个。库中的文件没有可以交给用户的路径（D-11）。
    private func copyPath(_ items: [Item]) throws {
        let urls = try items.filter { $0.storage == .reference }.flatMap { try library.filesForDrag($0) }
        guard !urls.isEmpty else { throw StorageError.notFound }
        PasteboardWriter.writeString(
            urls.map { $0.path(percentEncoded: false) }.joined(separator: "\n"), to: pasteboard,
            sourceBundleID: AppInfo.bundleIdentifier)
        showToast(urls.count == 1 ? "Copied the path" : "Copied \(urls.count) paths", systemImage: "doc.on.clipboard")
    }

    /// MW-01、SH-20：列表里的条目是预览，写入剪贴板前按 `id` 读取当前条目。
    private func current(_ items: [Item]) throws -> [Item] {
        try items.compactMap { try database.item(id: $0.id) }
    }

    /// 多选时（CB-25、D-35）：有文字时只粘贴文字，按选择的顺序用换行连接，跳过文件和图片；全是文件或图片时一起粘贴，
    /// 找不到的文件跳过。`included` 是实际写入的条目。只选了一张时同 `content(of:plainText:)`。
    func content(of items: [Item], plainText: Bool) throws -> (content: Content, included: [Item]) {
        guard items.count > 1 else {
            return (try content(of: items[0], plainText: plainText), items)
        }
        let texts = items.filter { !$0.isFile && $0.kind != .image }
        if !texts.isEmpty {
            let text = try texts.map { try self.plainText(of: $0, in: database.representations(of: $0)) }
            return (.text(text.joined(separator: "\n")), texts)
        }
        var contents: [Representation.Content] = []
        var included: [Item] = []
        for item in items {
            let start = (contents.map(\.itemIndex).max() ?? -1) + 1
            if item.isFile {
                guard let urls = try? library.filesForDrag(item) else { continue }
                for (index, url) in urls.enumerated() {
                    contents.append(
                        .init(
                            itemIndex: start + index, type: NSPasteboard.PasteboardType.fileURL.rawValue,
                            data: Data(url.absoluteString.utf8)))
                }
            } else {
                // 图片保留它的全部格式，作为剪贴板中单独的一项
                for representation in try database.representations(of: item) {
                    contents.append(
                        .init(
                            itemIndex: start + representation.itemIndex, type: representation.type,
                            data: representation.data))
                }
            }
            included.append(item)
        }
        guard !contents.isEmpty else { throw StorageError.notFound }
        return (.representations(contents), included)
    }

    /// 文件类条目粘贴文件本身；其他条目写回保存的全部格式，或只写纯文本。
    /// 文件一个都找不到时抛出 `StorageError.notFound`。
    func content(of item: Item, plainText: Bool) throws -> Content {
        if item.isFile {
            return .files(try library.filesForDrag(item))
        }
        let representations = try database.representations(of: item)
        if plainText || representations.isEmpty {
            return .text(try self.plainText(of: item, in: representations))
        }
        return .representations(representations.map(\.content))
    }

    /// CB-22、CB-26：没有保存纯文本格式时，按 ID 读取全文索引，避免粘贴时用到卡片里的开头。
    func plainText(of item: Item, in representations: [Representation]) throws -> String {
        if let text = representations.first(where: { $0.type == NSPasteboard.PasteboardType.string.rawValue }) {
            return String(decoding: text.data, as: UTF8.self)
        }
        guard let current = try database.item(id: item.id) else { throw StorageError.notFound }
        return current.searchText
    }

    // MARK: - 钉住（ST-20、ST-21、CB-33）

    /// 剪贴板或暂存中的条目移入库，从此不受保留策略影响。多选时一起撤销（PRD-01 §6.3）。
    private func pin(_ items: [Item]) {
        Task {
            let (pinned, convertedAny, failure, memberships) = await pinItems(items)
            guard !pinned.isEmpty else {
                if let failure { report(failure) }
                return
            }
            let undo = { [database] in try Self.unpin(pinned, memberships: memberships, in: database) }
            if let failure {
                report(failure, undo: undo)
                return
            }
            let message: LocalizedStringKey =
                switch (pinned.count, convertedAny) {
                case (1, true): "Pinned to Library · Reference converted to a copy"
                case (1, false): "Pinned to Library"
                case (let count, true):
                    "Pinned ^[\(count) item](inflect: true) to the library · References converted to copies"
                case (let count, false): "Pinned ^[\(count) item](inflect: true) to the library"
                }
            offerUndo(message, systemImage: "pin", undo: undo)
        }
    }

    /// 撤销钉住：多选的条目可能来自剪贴板和暂存，各自回到原来的区域。
    private static func unpin(
        _ items: [Item], memberships: [AppDatabase.StackMembership], in database: AppDatabase
    ) throws {
        try database.undoPinning(items, memberships: memberships)
    }

    /// 逐个钉住，返回钉住的条目（钉住前的状态）和是否有引用转为了副本。引用条目转为副本（设置项，默认开）；
    /// 文件很大又不能克隆时先询问，某一项选了「取消」只跳过这一项。
    /// ST-24：失败时也返回已完成的条目，调用方完成集合记录并提供撤销。
    private func pinItems(_ items: [Item]) async -> (
        pinned: [Item], convertedAny: Bool, failure: (any Error)?, memberships: [AppDatabase.StackMembership]
    ) {
        let items = items.filter { $0.zone != .library && $0.deletedAt == nil }
        let memberships: [AppDatabase.StackMembership]
        do {
            memberships = try database.stackMemberships(of: items.map(\.id))
        } catch {
            return ([], false, error, [])
        }
        let defaults = UserDefaults.standard
        let library = library
        var pinned: [Item] = []
        var convertedAny = false
        var failure: (any Error)?
        for item in items {
            var convertsReferences = defaults.bool(forKey: Preferences.Key.pinConvertsReferences)
            if convertsReferences {
                let threshold = Int64(defaults.integer(forKey: Preferences.Key.largeFileThresholdMB)) * 1_048_576
                if let size = library.sizeNeedingConfirmation(for: item, threshold: threshold) {
                    switch await askToCopyLargeFile(item, size: size) {
                    case .confirm: convertsReferences = true
                    case .alternate: convertsReferences = false
                    case .cancel: continue
                    }
                }
            }
            do {
                let converted = try await withProgress(
                    "Pinning “\(item.displayTitle)” to the library", systemImage: "pin"
                ) { [convertsReferences] progress in
                    try library.pin(item, convertsReferences: convertsReferences, progress: progress)
                }
                pinned.append(item)
                convertedAny = convertedAny || converted
            } catch {
                failure = error
                // ST-52：用户点了「取消」，后面的也不再钉住
                if error is CancellationError { break }
            }
        }
        return (pinned, convertedAny, failure, memberships)
    }

    /// ST-21：大文件询问。确认 = 复制一份，第三个选项 = 保持引用。
    private func askToCopyLargeFile(_ item: Item, size: Int64) async -> ConfirmationController.Choice {
        let sizeText = size.formatted(.byteCount(style: .file))
        return await withConfirmation {
            await confirmation.choose(
                .init(
                    systemImage: "doc.on.doc",
                    title: "“\(item.displayTitle)” is \(sizeText)",
                    message:
                        "Copy it into the library? Keeping a reference uses no space, but the item won't open if the original is deleted or its disk is disconnected.",
                    confirmTitle: "Copy (\(sizeText))",
                    alternateTitle: "Keep Reference"),
                on: host?.screen)
        }
    }

    // MARK: - 集合（ST-24）

    /// 把条目加入集合；还不在库中的条目先钉住到库，和钉住一样可能询问大文件。撤销时移出集合，钉住的条目回到原来的区域。
    private func addToCollection(_ items: [Item], _ collection: ItemCollection) {
        Task {
            let (pinned, _, failure, memberships) = await pinItems(items)
            let members = items.filter { $0.zone == .library && $0.deletedAt == nil } + pinned
            guard !members.isEmpty else {
                if let failure { report(failure) }
                return
            }
            do {
                let added = try database.addItems(members.map(\.id), to: collection.id)
                let undo = { [database] in
                    try database.removeItems(added, from: collection.id)
                    try Self.unpin(pinned, memberships: memberships, in: database)
                }
                if let failure {
                    report(failure, undo: undo)
                    return
                }
                offerUndo(
                    members.count == 1
                        ? "Added to “\(collection.name)”" : "Added \(members.count) items to “\(collection.name)”",
                    systemImage: "folder", undo: undo)
            } catch {
                // 集合写入失败时，也不能遗失已经钉住的条目的撤销入口。
                report(
                    error,
                    undo: pinned.isEmpty
                        ? nil
                        : { [database] in
                            try Self.unpin(pinned, memberships: memberships, in: database)
                        })
            }
        }
    }

    private func addToNewCollection(_ items: [Item]) async {
        if let collection = await createCollection() {
            addToCollection(items, collection)
        }
    }

    private func removeFromCollection(_ items: [Item], _ collection: ItemCollection) throws {
        let removed = items.map(\.id)
        try database.removeItems(removed, from: collection.id)
        offerUndo(
            items.count == 1
                ? "Removed from “\(collection.name)”" : "Removed \(items.count) items from “\(collection.name)”",
            systemImage: "folder"
        ) { [database] in
            try database.addItems(removed, to: collection.id)
        }
    }

    /// ST-24：新建空集合，返回新建的集合；取消时返回 nil。D-87：默认选中自动取的颜色，用户可以换。
    @discardableResult
    func createCollection() async -> ItemCollection? {
        do {
            guard
                let result = await askCollection(
                    title: "New Collection", confirmTitle: "Create",
                    initialName: String(localized: "Untitled Collection"), color: try database.nextCollectionColor())
            else { return nil }
            return try database.createCollection(named: result.name, color: result.color)
        } catch {
            report(error)
            return nil
        }
    }

    /// ST-24、D-87：修改集合的名称和颜色。
    func edit(_ collection: ItemCollection) async {
        guard
            let result = await askCollection(
                title: "Edit Collection", confirmTitle: "Save", initialName: collection.name, color: collection.color),
            result.name != collection.name || result.color != collection.color
        else { return }
        do {
            try database.updateCollection(collection.id, name: result.name, color: result.color)
        } catch {
            report(error)
        }
    }

    /// ST-24：删除集合前先确认；其中的条目留在库中。
    func delete(_ collection: ItemCollection) async {
        let confirmed = await withConfirmation {
            await confirmation.ask(
                .init(
                    systemImage: "folder.badge.minus",
                    title: "Delete “\(collection.name)”?",
                    message: "The items in this collection stay in the library.",
                    confirmTitle: "Delete", style: .destructive),
                on: host?.screen)
        }
        guard confirmed else { return }
        do {
            try database.deleteCollection(collection.id)
        } catch {
            report(error)
        }
    }

    /// 输入集合的名称和颜色。名称为空或取消时返回 nil。
    private func askCollection(
        title: LocalizedStringKey, confirmTitle: LocalizedStringKey, initialName: String, color: CollectionColor
    ) async -> (name: String, color: CollectionColor)? {
        await withConfirmation {
            await confirmation.askCollection(
                .init(
                    title: title, initialName: initialName, placeholder: "Collection Name", confirmTitle: confirmTitle),
                color: color, on: host?.screen)
        }
    }

    /// 输入名称（集合名称、ST-25 重命名）。名称为空或取消时返回 nil。
    /// D-58：用确认卡片而不是系统弹窗，不激活 wdrop，Sheet 不会因此收起。
    private func askName(
        title: LocalizedStringKey, confirmTitle: LocalizedStringKey, initialName: String,
        placeholder: LocalizedStringKey
    ) async -> String? {
        await withConfirmation {
            await confirmation.askName(
                .init(title: title, initialName: initialName, placeholder: placeholder, confirmTitle: confirmTitle),
                on: host?.screen)
        }
    }

    // MARK: - 重命名（ST-25）

    /// 只改 wdrop 中的显示名，可以撤销。之后文件被移动或改名、获取到网页标题时都不再自动改名。
    private func rename(_ item: Item) async {
        do {
            guard let item = try database.item(id: item.id),
                let name = await askName(
                    title: "Rename", confirmTitle: "Rename", initialName: item.title, placeholder: "Name"),
                name != item.title
            else { return }
            try database.rename(item.id, to: name)
            offerUndo("Renamed to “\(name)”", systemImage: "pencil") { [database] in
                try database.rename(item.id, to: item.title, isRenamed: item.isRenamed)
            }
        } catch {
            report(error)
        }
    }

    // MARK: - 修改内容和新建文本（ST-26、ST-27）

    /// ST-26：修改文字、链接、颜色的内容和名称，可以撤销。类型按修改后的文字重新判定（PRD-00 §8.3），
    /// 不再是网址的链接变成文字。内容不能修改的条目改为重命名（ST-25）。
    private func edit(_ item: Item) async {
        do {
            guard let item = try database.item(id: item.id), item.deletedAt == nil else { return }
            guard item.isContentEditable else {
                await rename(item)
                return
            }
            guard !textEntry.focusIfPresented() else { return }
            let representations = try database.representations(of: item)
            let text = try plainText(of: item, in: representations)
            let name = item.isRenamed ? item.title : ""
            _ = await withTextEntry {
                await textEntry.ask(
                    .init(
                        title: "Edit", confirmTitle: "Save", name: name, text: text,
                        losesFormatting: item.kind == .richText),
                    on: host?.screen
                ) { result in
                    guard result.text != text || result.name != name else { return true }
                    guard var entry = ClipboardEntry(text: result.text) else { return false }
                    do {
                        // 卡片开着时可能被自动清理或删除；保存失败时保留卡片里的输入。
                        guard let current = try self.database.item(id: item.id), current.deletedAt == nil else {
                            self.showToast("This item no longer exists.", systemImage: "exclamationmark.triangle")
                            return false
                        }
                        if !result.name.isEmpty {
                            entry.item.title = result.name
                            entry.item.isRenamed = true
                        }
                        if result.text == text {
                            // 只改了名称：保留原来的格式，富文本不会变成纯文字
                            try self.database.rename(item.id, to: entry.item.title, isRenamed: entry.item.isRenamed)
                        } else {
                            try self.database.replaceContent(
                                of: item.id, with: entry.item, representations: entry.representations)
                        }
                        let previous = representations.map(\.content)
                        self.offerUndo("Changes saved", systemImage: "pencil") { [database = self.database] in
                            try database.replaceContent(of: item.id, with: item, representations: previous)
                        }
                        return true
                    } catch {
                        self.report(error)
                        return false
                    }
                }
            }
        } catch {
            report(error)
        }
    }

    /// ST-27：写一段文字放进库，可以撤销；传入集合时同时加入它。返回新的条目，放弃时返回 nil。
    @discardableResult
    func newText(in collection: ItemCollection?) async -> Item? {
        guard !textEntry.focusIfPresented() else { return nil }
        guard
            let result = await withTextEntry({
                await textEntry.ask(.init(title: "New Text", confirmTitle: "Add"), on: host?.screen)
            }),
            var entry = ClipboardEntry(text: result.text)
        else { return nil }
        entry.item.zone = .library
        if !result.name.isEmpty {
            entry.item.title = result.name
            entry.item.isRenamed = true
        }
        do {
            let item = try database.insert(entry.item, representations: entry.representations)
            if let collection {
                try database.addItems([item.id], to: collection.id)
            }
            offerUndo(
                collection.map { "Added to “\($0.name)”" } ?? "Added to the library", systemImage: "square.and.pencil"
            ) { [database] in
                // D-12：手写的内容也先进「最近删除」，误按 ⌘Z 不会彻底丢掉
                try database.markDeleted([item.id])
            }
            return item
        } catch {
            report(error)
            return nil
        }
    }

    // MARK: - 删除和恢复

    /// CB-34、ST-23：库中的条目移到「最近删除」，其他条目直接删除；都可以撤销。
    /// 在「最近删除」中删除时，先确认再彻底删除。多选的条目在同一个标签中，处理方式相同。
    private func delete(_ items: [Item]) throws {
        guard let first = items.first else { return }
        let ids = items.map(\.id)
        if first.deletedAt != nil {
            Task { await deletePermanently(ids) }
            return
        }
        let deletion = try database.deleteReversibly(ids)
        if library.isStorageAvailable {
            let paths = library.store.paths
            let db = database
            Task.detached(priority: .utility) {
                await PreviewLoader.reconcileDiskThumbnails(in: paths, database: db)
            }
        }
        let message: LocalizedStringKey =
            switch (items.count, first.zone == .library) {
            case (1, true): "Moved to Recently Deleted"
            case (1, false): "Deleted"
            case (let count, true): "Moved \(count) items to Recently Deleted"
            case (let count, false): "Deleted \(count) items"
            }
        offerUndo(message, systemImage: "trash") { [database] in
            try database.undoDeletion(deletion)
        }
    }

    private func deletePermanently(_ ids: [Item.ID]) async {
        let confirmed = await withConfirmation {
            await confirmation.ask(
                .init(
                    systemImage: "trash",
                    title: ids.count == 1 ? "Delete permanently?" : "Delete \(ids.count) items permanently?",
                    message: ids.count == 1
                        ? "This item will be removed from wdrop. You can't undo this."
                        : "These items will be removed from wdrop. You can't undo this.",
                    confirmTitle: "Delete", style: .destructive
                ),
                on: host?.screen
            )
        }
        guard confirmed else { return }
        do {
            try database.deletePermanently(ids)
            reclaimSpace()
        } catch {
            report(error)
        }
    }

    /// 彻底删除后立即清理不再使用的内容（ST-50），不用等下一次定期清理，存储页面上的占用随之减少（ST-53）。
    func reclaimSpace() {
        let library = library
        Task.detached(priority: .utility) {
            try? library.cleanUp(Library.CleanupPolicy(userDefaults: .standard))
            if library.isStorageAvailable {
                await PreviewLoader.reconcileDiskThumbnails(in: library.store.paths, database: library.database)
            }
        }
    }

    /// U-08、ST-53：磁盘清理在后台执行，完成后通知界面释放内存缓存。
    func clearCache(onCleared: (@MainActor () -> Void)? = nil) {
        let library = library
        Task {
            do {
                try await inBackground { try library.clearCache() }
                onCleared?()
                showToast("Cache cleared", systemImage: "sparkles")
            } catch {
                report(error)
            }
        }
    }

    private func restore(_ items: [Item]) throws {
        guard !items.isEmpty else { return }
        try database.restore(items.map(\.id))
        showToast(
            items.count == 1 ? "Restored to Library" : "Restored \(items.count) items to Library",
            systemImage: "arrow.uturn.backward")
    }

    /// ST-14：一键清空暂存，可以撤销。引用条目的原文件不受影响（ST-12）。
    func clearShelf() {
        do {
            let ids = try database.items(in: .shelf).map(\.id)
            guard !ids.isEmpty else { return }
            try database.markDeleted(ids)
            offerUndo("Cleared the shelf", systemImage: "trash") { [database] in
                try database.restore(ids)
            }
        } catch {
            report(error)
        }
    }

    /// ST-32、D-43：按住 ⌘ 拖出库中的条目、目标 App 把文件移走后，从库中移除，不进「最近删除」：文件已经交给用户。
    ///
    /// Finder 在拖拽结束后才在后台移动文件，大文件和跨磁盘时要更久，所以松手后在约 1 分钟内反复核对：
    /// 每个条目的文件全部移走时才取出，到时仍在原处的条目保留。核对要等内容库的锁，在后台进行。
    func takeOut(_ exports: [Library.DragExport]) {
        let library = library
        var pending = exports.filter { $0.item.zone == .library && $0.item.deletedAt == nil }
        guard !pending.isEmpty else { return }
        Task {
            for delay in Self.takeOutChecks {
                try? await Task.sleep(for: delay)
                let remaining = pending
                do {
                    let ids = Set(try await inBackground { try library.takeOut(remaining) })
                    guard !ids.isEmpty else { continue }
                    pending.removeAll { ids.contains($0.item.id) }
                    reclaimSpace()
                    showToast(
                        "Taken out of the library · ^[\(ids.count) item](inflect: true)",
                        systemImage: "tray.and.arrow.up")
                } catch {
                    report(error)
                    return
                }
                if pending.isEmpty { return }
            }
        }
    }

    /// ST-32：松手后核对文件是否已经移走的间隔，先快后慢，共约 1 分钟。
    private static let takeOutChecks: [Duration] = [
        .zero, .milliseconds(300), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30),
    ]

    /// ST-53：清理建议中的闲置暂存条目，可以撤销。
    func removeFromShelf(_ ids: [Item.ID]) {
        guard !ids.isEmpty else { return }
        do {
            try database.markDeleted(ids)
            offerUndo("Removed ^[\(ids.count) item](inflect: true) from the shelf", systemImage: "trash") {
                [database] in
                try database.restore(ids)
            }
        } catch {
            report(error)
        }
    }

    /// MW-02：清空最近删除，先确认；彻底删除后不能恢复。
    func emptyRecentlyDeleted() {
        Task {
            let confirmed = await withConfirmation {
                await confirmation.ask(
                    .init(
                        systemImage: "trash",
                        title: "Empty Recently Deleted?",
                        message: "All items in Recently Deleted will be removed from wdrop. You can't undo this.",
                        confirmTitle: "Empty", style: .destructive),
                    on: host?.screen)
            }
            guard confirmed else { return }
            do {
                try database.deletePermanently(try database.recentlyDeletedItems().map(\.id))
                reclaimSpace()
            } catch {
                report(error)
            }
        }
    }

    // MARK: - 存储方式（PRD-02 §8）

    private func convertToCopy(_ item: Item) {
        let library = library
        Task {
            do {
                try await withProgress("Copying “\(item.displayTitle)”", systemImage: "doc.on.doc") { progress in
                    try library.convertToCopy(item, progress: progress)
                }
                showToast("Converted to a copy", systemImage: "doc.on.doc")
            } catch {
                report(error)
            }
        }
    }

    /// 剪切进库（PRD-02 §9）：第一次剪切时先说明，确认后不再提示。完成后可以撤销，撤销等同于放回原处。
    private func moveIntoLibrary(_ item: Item) {
        let library = library
        Task {
            guard await explainCutIfNeeded() else { return }
            do {
                try await withProgress("Moving “\(item.displayTitle)” into the library", systemImage: "scissors") {
                    progress in
                    try library.moveIntoLibrary(item, progress: progress)
                }
                offerPutBack(item, message: "Moved into the library")
            } catch {
                report(error)
            }
        }
    }

    /// PRD-02 §9 第 7 步：第一次剪切时说明文件会移进 wdrop，原位置不再保留，可以随时放回原处。
    func explainCutIfNeeded() async -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Preferences.Key.hasExplainedCut) else { return true }
        let confirmed = await withConfirmation {
            await confirmation.ask(
                .init(
                    systemImage: "scissors",
                    title: "Cutting moves files into wdrop",
                    message:
                        "Files move into the wdrop library and leave their original location. You can put them back at any time. This message appears only once.",
                    confirmTitle: "Move into Library"),
                on: host?.screen)
        }
        if confirmed {
            defaults.set(true, forKey: Preferences.Key.hasExplainedCut)
        }
        return confirmed
    }

    /// PRD-02 §9 第 5 步：剪切后显示 5 秒「撤销」，撤销等同于放回原处。
    func offerPutBack(_ item: Item, message: LocalizedStringKey) {
        let library = library
        offerUndo(message, systemImage: "scissors") { [weak self] in
            Task {
                do {
                    guard let self, let moved = try library.database.item(id: item.id) else { return }
                    _ = try await self.withProgress(
                        "Putting back “\(moved.displayTitle)”", systemImage: "arrow.uturn.backward"
                    ) { progress in
                        try library.putBack(moved, progress: progress)
                    }
                    self.showToast("Put back in the original location", systemImage: "arrow.uturn.backward")
                } catch {
                    self?.report(error)
                }
            }
        }
    }

    private func putBack(_ item: Item) {
        let library = library
        Task {
            do {
                let urls = try await withProgress(
                    "Putting back “\(item.displayTitle)”", systemImage: "arrow.uturn.backward"
                ) { progress in
                    try library.putBack(item, progress: progress)
                }
                // 原位置有同名文件时，新文件名加了序号
                let renamed = urls.contains { $0.path(percentEncoded: false) != item.originalPath }
                showToast(
                    renamed ? "Put back with a new name" : "Put back in the original location",
                    systemImage: "arrow.uturn.backward")
            } catch {
                report(error)
            }
        }
    }

    /// 导出到：选择文件夹，导出一份，库中保留。
    private func export(_ item: Item) {
        guard let directory = chooseFolder(prompt: String(localized: "Export")) else { return }
        let library = library
        Task {
            do {
                let urls = try await withProgress(
                    "Exporting “\(item.displayTitle)”", systemImage: "square.and.arrow.up"
                ) {
                    progress in
                    try library.export(item, to: directory, progress: progress)
                }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            } catch {
                report(error)
            }
        }
    }

    /// 重新定位：引用丢失后，选择文件现在的位置。
    private func relocate(_ item: Item) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = item.kind == .folder
        panel.canChooseFiles = item.kind != .folder
        panel.prompt = String(localized: "Relocate")
        panel.message = String(localized: "Choose where “\(item.displayTitle)” is now.")
        guard runModal({ panel.runModal() }) == .OK, let url = panel.url else { return }
        do {
            try library.relocate(item, to: url)
        } catch {
            report(error)
        }
    }

    private func chooseFolder(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return runModal({ panel.runModal() }) == .OK ? panel.url : nil
    }

    private func runModal<T>(_ body: () -> T) -> T {
        guard let host else { return body() }
        return host.runModal(body)
    }

    // MARK: - 打开

    /// 链接用浏览器打开；文件用默认 App 打开。库中的文件先导出一份再打开，库内部的路径不交给其他 App（D-11）。
    private func open(_ item: Item) throws {
        if item.isFile {
            for url in try library.filesForDrag(item) {
                NSWorkspace.shared.open(url)
            }
        } else if item.kind == .link, let link = try database.item(id: item.id)?.searchText,
            let url = URL(string: link)
        {
            // MW-01：管理窗口中的条目只读了全文的开头，长网址要重新读取
            NSWorkspace.shared.open(url)
        } else {
            return
        }
        host?.didHandOff()
    }

    /// 在 Finder 中显示（ST-34）：只有引用的文件在用户自己的文件夹中；库中的文件不能在 Finder 中显示（D-11）。
    private func reveal(_ item: Item) {
        guard item.storage == .reference, let urls = try? library.filesForDrag(item) else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        host?.didHandOff()
    }
}
