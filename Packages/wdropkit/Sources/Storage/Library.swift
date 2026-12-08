import Core
import Foundation
import UniformTypeIdentifiers

/// 暂存与库的文件操作（PRD-02）：放进来、钉住、转换存储方式、放回原处、导出、检查引用、清理。
///
/// 复制、剪切、计算指纹会读取文件内容，除了 `currentURL(of:)` 以外都应在后台调用。
public struct Library: Sendable {
    public let database: AppDatabase
    public let store: ContentStore
    /// 磁盘数据库打开失败时，只保留临时的剪贴板记录；禁止文件导入和真实内容库清理（PRD-02 §9）。
    public let databaseError: (any Error)?
    public var isStorageAvailable: Bool { databaseError == nil }
    /// PRD-02 §10：显示、挂载事件和定期检查共用顺序，旧检查不能最后写回过时状态。
    /// 独立于复制使用的锁，磁盘复制不会拖住引用刷新。
    private let referenceHealthAccess = NSLock()

    public init(database: AppDatabase, store: ContentStore) {
        self.database = database
        self.store = store
        databaseError = nil
    }

    /// App 启动和测试共用同一条降级路径，不能把空数据库当作真实内容库的引用清单。
    public static func open(at paths: AppPaths) -> Library {
        do {
            // D-12：上次把数据库和内容库移到一旁没有完成时，先移完。完成前不能建出空数据库：
            // 之后的清理会把留在原处、没有登记的内容当作不再使用而删除
            try finishSettingAside(paths)
            try paths.createDirectories()
            #if DEBUG
                try setAsideIfErasing(paths)
            #endif
            let database = try AppDatabase.open(at: paths.database, backups: paths.backups)
            return Library(database: database, store: ContentStore(paths: paths))
        } catch {
            return Library(paths: paths, databaseError: error)
        }
    }

    /// 等正在进行的文件操作结束：导入、转换、放回和清理都在文件锁内完成（PRD-02 §9）。
    /// 安装更新前用（UP-05）；复制大文件时可能要等很久，不能在主线程调用。
    public func waitForFileOperations() {
        store.withExclusiveAccess {}
    }

    // MARK: - 移到一旁（D-12）

    /// 移动文件。测试中替换掉，模拟中途失败。
    typealias Move = (URL, URL) throws -> Void

    #if DEBUG
        /// D-12：调试版切换分支后，GRDB 会清空表结构不一致的数据库；之后的清理把内容库中没有登记的文件全部删除，
        /// 剪切进库的唯一一份也在其中。清空前把数据库和内容库一起移到 `SetAside/<时间>/`，两者放回原处即可恢复。
        /// 移动前先写下标记：中途失败或退出时，下次打开库之前由 `finishSettingAside` 继续移完。
        static func setAsideIfErasing(
            _ paths: AppPaths, at date: Date = .now, move: Move = FileManager.default.moveItem
        ) throws {
            guard try AppDatabase.wouldErase(at: paths.database) else { return }
            let manager = FileManager.default
            let stamp = date.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
            var name = stamp
            var suffix = 2
            while manager.fileExists(atPath: paths.setAside.appending(path: name).path(percentEncoded: false)) {
                name = "\(stamp) \(suffix)"
                suffix += 1
            }
            try manager.createDirectory(at: paths.setAside, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: paths.setAsideMarker, options: .atomic)
            try finishSettingAside(paths, move: move)
            try paths.createDirectories()
        }
    #endif

    /// D-12：按标记把数据库和内容库中还在原处的部分移到 `SetAside/<名称>/`，全部移完后才去掉标记。
    /// 标记读不出来或移动失败时抛出：App 改用临时数据库，不打开磁盘上的数据库，也不清理内容库。正式版也检查，
    /// 调试版中途退出后再运行正式版，同样不能建出空数据库。
    static func finishSettingAside(_ paths: AppPaths, move: Move = FileManager.default.moveItem) throws {
        let manager = FileManager.default
        let marker = paths.setAsideMarker
        guard manager.fileExists(atPath: marker.path(percentEncoded: false)) else { return }
        let name = String(decoding: try Data(contentsOf: marker), as: UTF8.self)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let destination = paths.setAside.appending(path: name, directoryHint: .isDirectory)
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let database = paths.database.path(percentEncoded: false)
        let sources = ["", "-wal", "-shm"].map { URL(filePath: database + $0) } + [paths.blobs]
        for source in sources where manager.fileExists(atPath: source.path(percentEncoded: false)) {
            // 同名时保留两者，不覆盖已经移过去的部分
            try move(source, ContentStore.availableURL(for: destination.appending(path: source.lastPathComponent)))
        }
        try manager.removeItem(at: marker)
    }

    private init(paths: AppPaths, databaseError: any Error) {
        database = try! AppDatabase.inMemory()
        store = ContentStore(paths: paths)
        self.databaseError = databaseError
    }

    private func requireStorage() throws {
        guard isStorageAvailable else { throw StorageError.databaseUnavailable }
    }

    // MARK: - 放进来（PRD-02 §4）

    /// 拖入的文件（ST-01、ST-03）。剪切的文件一律放进库（D-09）；一次多个文件时形成一个堆（ST-05）。
    /// 任一个文件失败或取消时（ST-52），已经剪切进来的文件放回原处，不留下半个堆。
    @discardableResult
    public func addFiles(
        _ urls: [URL], to zone: Zone, as storage: StorageMode, sourceApp: String? = nil,
        sourceAppName: String? = nil, at date: Date = .now, progress: Progress? = nil
    ) throws -> Item {
        try requireStorage()
        return try store.withExclusiveAccess {
            try addFilesLocked(
                urls, to: zone, as: storage, sourceApp: sourceApp, sourceAppName: sourceAppName, at: date,
                progress: progress
            ) { item, files in
                if files.isEmpty { return try database.insert(item) }
                return try database.insert(item, files: files)
            }
        }
    }

    /// MC-20：复用堆和副本回滚。调用者在同一事务中保存条目、检查授权并登记活动。
    package func addAgentFiles(
        _ urls: [URL], as storage: StorageMode, sourceApp: String, sourceAppName: String,
        largeFileThreshold: Int64, validate: @escaping (URL) throws -> Void,
        persist: (Item, [Item]) throws -> Item
    ) throws -> Item {
        try requireStorage()
        guard storage != .moved else { throw StorageError.protectedLocation }
        return try store.withExclusiveAccess {
            let requiresCloning =
                storage == .copy && urls.map(ContentStore.allocatedSize(of:)).reduce(0, +) > largeFileThreshold
            return try addFilesLocked(
                urls, to: .shelf, as: storage, sourceApp: sourceApp, sourceAppName: sourceAppName, at: .now,
                progress: nil, requiresCloning: requiresCloning, validate: validate, persist: persist)
        }
    }

    private func addFilesLocked(
        _ urls: [URL], to zone: Zone, as storage: StorageMode, sourceApp: String?,
        sourceAppName: String?, at date: Date, progress: Progress?, requiresCloning: Bool = false,
        validate: ((URL) throws -> Void)? = nil, persist: (Item, [Item]) throws -> Item
    ) throws -> Item {
        guard !urls.isEmpty else { throw StorageError.notFound }
        let zone = storage == .moved ? Zone.library : zone
        // 引用只记下位置，不读写内容
        let sizes = urls.map { storage == .reference ? 0 : (try? store.resolve($0)).map(ContentStore.byteSize) ?? 0 }
        let parts = Self.split(progress, bytes: sizes)
        var files: [Item] = []
        var moves: [ContentStore.PendingMove] = []
        var copies: [ContentStore.PendingCopy] = []
        do {
            for (url, part) in zip(urls, parts) {
                try FileCopier.checkCancellation(progress)
                var file = try makeFile(
                    url, as: storage, at: date, moves: &moves, copies: &copies, progress: part,
                    requiresCloning: requiresCloning, validate: validate)
                file.zone = zone
                file.sourceApp = sourceApp
                file.sourceAppName = sourceAppName
                files.append(file)
            }
            let root: Item
            let members: [Item]
            if files.count == 1 {
                root = files[0]
                members = []
            } else {
                let kinds = Set(files.map(\.kind))
                var stack = Item(
                    zone: zone, storage: storage, kind: kinds.count == 1 ? kinds.first! : .file,
                    title: files.map(\.title).joined(separator: ", "),
                    searchText: files.compactMap { $0.lastKnownPath ?? $0.originalPath }.joined(separator: "\n"),
                    sourceApp: sourceApp, sourceAppName: sourceAppName, createdAt: date)
                stack.byteSize = files.compactMap(\.byteSize).reduce(0, +)
                if storage == .reference { stack.health = .ok }
                root = stack
                members = files
            }
            try FileCopier.checkCancellation(progress)
            let saved = try persist(root, members)
            finishMoves(moves)
            Self.complete(progress)
            return saved
        } catch {
            try rollbackCopies(copies)
            try rollbackMoves(moves)
            throw error
        }
    }

    /// 一个文件按存储方式记录：引用只保存书签，副本复制一份，剪切把文件移进库（PRD-02 §2.2）。
    private func makeFile(
        _ url: URL, as storage: StorageMode, at date: Date, moves: inout [ContentStore.PendingMove],
        copies: inout [ContentStore.PendingCopy],
        progress: Progress?, requiresCloning: Bool, validate: ((URL) throws -> Void)?
    ) throws -> Item {
        // PRD-02 §12：记录实际目标的名称和路径，剪切链接后才能放回原处。
        let url = try store.resolve(url)
        let path = url.path(percentEncoded: false)
        var file = Item(
            zone: .shelf, storage: storage, kind: ItemKind(fileType: Self.fileType(of: url)),
            title: url.lastPathComponent, searchText: path, createdAt: date)
        switch storage {
        case .reference:
            try validate?(url)
            guard FileManager.default.isReadableFile(atPath: path) else { throw StorageError.notReadable }
            file.bookmark = try FileBookmark.make(for: url)
            file.lastKnownPath = path
            file.health = .ok
            file.byteSize = ContentStore.allocatedSize(of: url)
        case .copy:
            let stored = try store.prepareCopy(
                of: url, progress: progress, requiresCloning: requiresCloning, validate: validate)
            copies.append(stored)
            file.blobHash = stored.hash
            file.byteSize = stored.byteSize
            // 副本的原文件留在原处，记下位置供参考
            file.lastKnownPath = path
        case .moved:
            let stored = try store.prepareMove(of: url, progress: progress)
            moves.append(stored)
            file.blobHash = stored.hash
            file.byteSize = stored.byteSize
            file.originalPath = path
        }
        return file
    }

    private func finishMoves(_ moves: [ContentStore.PendingMove]) {
        // 数据库已经提交；移到废纸篓失败的重复原文件保留在 staging，下次维护再处理。
        for move in moves { try? store.finishMove(move) }
    }

    private func rollbackMoves(_ moves: [ContentStore.PendingMove]) throws {
        var failure: (any Error)?
        // 相同内容的新 blob 由第一个文件建立，先恢复后来的重复原文件，最后才移走新 blob。
        for move in moves.reversed() {
            do { try store.rollbackMove(move) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    /// ST-52：调用者持有库锁；确认没有条目引用后才回收本次新增的副本。
    private func rollbackCopies(_ copies: [ContentStore.PendingCopy]) throws {
        var failure: (any Error)?
        for copy in copies where copy.installedNewContent {
            do {
                if try database.itemCount(withBlobHash: copy.hash) == 0 { try store.removeContent(copy.hash) }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }

    /// ST-52：一次操作的多个文件共用一个进度，每个文件按字节数分得一份。
    private static func split(_ progress: Progress?, bytes: [Int64]) -> [Progress?] {
        guard let progress else { return bytes.map { _ in nil } }
        progress.totalUnitCount = max(bytes.reduce(0, +), 1)
        return bytes.map { Progress(totalUnitCount: 1, parent: progress, pendingUnitCount: $0) }
    }

    /// 没有内容要读写的部分（如引用）不会推进进度，完成时补满。
    private static func complete(_ progress: Progress?) {
        guard let progress else { return }
        progress.completedUnitCount = progress.totalUnitCount
    }

    static func fileType(of url: URL) -> UTType {
        (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension) ?? .data
    }

    // MARK: - 钉住和存储方式转换（PRD-02 §3、§8）

    /// 引用条目的文件总大小超过 `threshold`，且无法用 APFS 克隆（例如跨磁盘）时返回大小：钉住前先询问（ST-21）。
    public func sizeNeedingConfirmation(for item: Item, threshold: Int64) -> Int64? {
        guard item.storage == .reference else { return nil }
        let urls = (try? references(in: item))?.compactMap { currentURL(of: $0) } ?? []
        return sizeNeedingConfirmation(for: urls, threshold: threshold)
    }

    /// 拖到「钉住到库」上的文件：总大小超过 `threshold` 且无法克隆时返回大小（ST-21，PRD-02 §14）。
    public func sizeNeedingConfirmation(for urls: [URL], threshold: Int64) -> Int64? {
        let size = urls.map(ContentStore.allocatedSize(of:)).reduce(0, +)
        guard size > threshold else { return nil }
        let canClone = urls.allSatisfy { (try? store.isOnLibraryVolume($0, store.paths)) == true }
        return canClone ? nil : size
    }

    /// 钉住到库（ST-20、CB-33）。`convertsReferences` 为 true 时（设置项，默认开）引用条目先转为副本，
    /// 原文件以后被删除也不影响。原文件已经找不到时保持引用。返回是否转为了副本。
    @discardableResult
    public func pin(_ item: Item, convertsReferences: Bool, progress: Progress? = nil) throws -> Bool {
        try requireStorage()
        return try store.withExclusiveAccess {
            try pinLocked(item, convertsReferences: convertsReferences, progress: progress)
        }
    }

    private func pinLocked(_ item: Item, convertsReferences: Bool, progress: Progress?) throws -> Bool {
        guard let item = try database.item(id: item.id) else { throw StorageError.notFound }
        var converted = false
        if convertsReferences, item.storage == .reference {
            do {
                try convert(item, to: .copy, zone: .library, progress: progress)
                converted = true
            } catch StorageError.notFound {
                converted = false
            }
        }
        if !converted { try database.move([item.id], to: .library) }
        Self.complete(progress)
        return converted
    }

    /// MC-21、MC-22：复制仍由库负责，最后由调用者在一个事务中钉住、加入集合并记活动。
    package func pinForAgent(
        _ item: Item, convertsReferences: Bool, largeFileThreshold: Int64,
        validate: @escaping (URL) throws -> Void, persist: @escaping ([Item], [Item]) throws -> Void
    ) throws {
        try requireStorage()
        try store.withExclusiveAccess {
            guard let latest = try database.item(id: item.id) else { throw StorageError.notFound }
            if latest.zone != .library, convertsReferences, latest.storage == .reference {
                do {
                    try convertLocked(
                        latest, to: .copy, zone: .library, progress: nil,
                        largeFileThreshold: largeFileThreshold, validate: validate, persist: persist)
                    return
                } catch StorageError.notFound {
                    // ST-20：原文件找不到时，仍可以把引用钉住。
                }
            }
            try FileCopier.checkCancellation(nil)
            try persist([], [])
        }
    }

    /// 引用转为副本（PRD-02 §8）：复制原文件进库，原文件不动。取消时保持引用（ST-52）。
    public func convertToCopy(_ item: Item, progress: Progress? = nil) throws {
        try convert(item, to: .copy, progress: progress)
    }

    /// 引用「剪切进库」（PRD-02 §8、§9）：原文件移进库，条目放进库。取消时原文件留在原处（ST-52）。
    public func moveIntoLibrary(_ item: Item, progress: Progress? = nil) throws {
        try convert(item, to: .moved, zone: .library, progress: progress)
    }

    private func convert(_ item: Item, to storage: StorageMode, zone: Zone? = nil, progress: Progress?) throws {
        try requireStorage()
        try store.withExclusiveAccess { try convertLocked(item, to: storage, zone: zone, progress: progress) }
    }

    private func convertLocked(
        _ item: Item, to storage: StorageMode, zone: Zone?, progress: Progress?,
        largeFileThreshold: Int64? = nil, validate: ((URL) throws -> Void)? = nil,
        persist: (([Item], [Item]) throws -> Void)? = nil
    ) throws {
        guard let item = try database.item(id: item.id) else { throw StorageError.notFound }
        guard item.storage == .reference else { return }
        let referenced = try references(in: item)
        let sources = referenced.map { currentURL(of: $0).flatMap { try? store.resolve($0) } }
        let requiresCloning =
            largeFileThreshold.map { threshold in
                sources.compactMap { $0 }.map(ContentStore.allocatedSize(of:)).reduce(0, +) > threshold
            } ?? false
        let parts = Self.split(progress, bytes: sources.map { $0.map(ContentStore.byteSize) ?? 0 })
        var converted: [Item] = []
        var moves: [ContentStore.PendingMove] = []
        var copies: [ContentStore.PendingCopy] = []
        do {
            for (index, var file) in referenced.enumerated() {
                try FileCopier.checkCancellation(progress)
                guard let source = sources[index] else { throw StorageError.notFound }
                let stored: (hash: String, byteSize: Int64)
                if storage == .moved {
                    let move = try store.prepareMove(of: source, progress: parts[index])
                    moves.append(move)
                    stored = (move.hash, move.byteSize)
                    file.originalPath = move.original.path(percentEncoded: false)
                } else {
                    let copy = try store.prepareCopy(
                        of: source, progress: parts[index], requiresCloning: requiresCloning, validate: validate)
                    copies.append(copy)
                    stored = (copy.hash, copy.byteSize)
                }
                file.storage = storage
                file.zone = zone ?? file.zone
                file.blobHash = stored.hash
                file.byteSize = stored.byteSize
                file.health = nil
                file.bookmark = nil
                converted.append(file)
            }
            if item.isStack {
                var stack = item
                stack.storage = storage
                stack.zone = zone ?? stack.zone
                stack.health = nil
                converted.append(stack)
            }
            // PRD-02 §9：文件、堆及所在区域一次提交，写入任何一行失败都回滚全部原文件。
            try FileCopier.checkCancellation(progress)
            if let persist {
                try persist(item.isStack ? referenced + [item] : referenced, converted)
            } else {
                try database.updateStorage(converted, zone: zone)
            }
            finishMoves(moves)
            Self.complete(progress)
        } catch {
            try rollbackCopies(copies)
            try rollbackMoves(moves)
            throw error
        }
    }

    /// 放回原处（PRD-02 §8、§9）：剪切进库的文件移回原来的位置，条目从库中移除。
    /// 原位置已有同名文件时保留两者，新文件名加「 2」。返回文件现在的位置。
    /// ST-52：取消时条目留在库中，已经放回去的拷贝移到废纸篓。
    @discardableResult
    public func putBack(_ item: Item, progress: Progress? = nil) throws -> [URL] {
        try requireStorage()
        return try store.withExclusiveAccess { try putBackLocked(item, progress: progress) }
    }

    private func putBackLocked(_ item: Item, progress: Progress?) throws -> [URL] {
        guard let item = try database.item(id: item.id) else { throw StorageError.notFound }
        guard item.storage == .moved else { return [] }
        let files = try files(in: item)
        let parts = Self.split(progress, bytes: files.map { $0.byteSize ?? 0 })
        var restored: [URL] = []
        do {
            // PRD-02 §9：整批放回及数据库删除成功前保留 blob，失败或退出后仍能重试。
            for (file, part) in zip(files, parts) {
                try FileCopier.checkCancellation(progress)
                restored.append(try putBackContent(of: file, progress: part))
            }
            try database.deletePermanently([item.id])
        } catch {
            // 已放回的拷贝只移到废纸篓；即使外部 App 已修改它，也不直接删除。
            for url in restored.reversed() { try? store.moveToTrash(url) }
            throw error
        }
        // 数据库提交后不再回滚输出文件。清理失败只留下冗余拷贝，由下次维护继续处理。
        for hash in Set(files.compactMap(\.blobHash)) where (try? database.itemCount(withBlobHash: hash)) == 0 {
            try? store.removeContent(hash)
        }
        Self.complete(progress)
        return restored
    }

    private func putBackContent(of file: Item, progress: Progress?) throws -> URL {
        guard let hash = file.blobHash, let path = file.originalPath else { throw StorageError.notFound }
        return try store.putBack(hash, to: URL(filePath: path), progress: progress)
    }

    /// 导出到…（PRD-02 §8）：选择位置导出一份，库中保留。取消时已经导出的文件保留，导出了一半的删除（ST-52）。
    @discardableResult
    public func export(_ item: Item, to directory: URL, progress: Progress? = nil) throws -> [URL] {
        let files = try files(in: item)
        let parts = Self.split(progress, bytes: files.map { $0.byteSize ?? 0 })
        let urls = try zip(files, parts).map { file, part in
            try FileCopier.checkCancellation(progress)
            guard let hash = file.blobHash else { throw StorageError.notFound }
            return try store.export(hash, named: file.exportName, to: directory, progress: part)
        }
        Self.complete(progress)
        return urls
    }

    /// 重新定位…（PRD-02 §8）：引用丢失后，让用户选择文件现在的位置。
    public func relocate(_ item: Item, to url: URL) throws {
        try requireStorage()
        try store.withExclusiveAccess {
            try database.relocateReference(
                item.id, bookmark: FileBookmark.make(for: url), path: url.path(percentEncoded: false),
                title: url.lastPathComponent)
        }
    }

    // MARK: - 拖出和预览（PRD-02 §7）

    /// 拖出时交出的文件（ST-30、ST-31）：引用交出原文件；副本和剪切先导出到 `outbox/`，库中的文件始终不动（D-11）。
    /// 一个文件都找不到时抛出 `StorageError.notFound`。
    public func filesForDrag(_ item: Item) throws -> [URL] {
        try prepareFileDrag(item).urls
    }

    /// 文件现在的位置，用于预览和 Quick Look：引用先解析书签，找不到时用最后已知的路径；副本和剪切是库中的文件。
    /// 库中的路径只能在 wdrop 内部读取，不能交给其他 App（D-11）。
    public func currentURL(of item: Item) -> URL? {
        if let hash = item.blobHash {
            return store.url(forHash: hash)
        }
        if let bookmark = item.bookmark, let resolved = try? FileBookmark.resolve(bookmark) {
            return resolved.url
        }
        return item.lastKnownPath.map { URL(filePath: $0) }
    }

    /// 条目本身，或堆中的文件。
    public func files(in item: Item) throws -> [Item] {
        item.isStack ? try database.files(in: item) : [item]
    }

    private func references(in item: Item) throws -> [Item] {
        try files(in: item).filter { $0.storage == .reference }
    }

    // MARK: - 引用健康（PRD-02 §10）

    /// 检查引用条目的原文件，状态变化时保存。文件被移动或改名时更新书签和路径。堆按其中的文件汇总：
    /// 有文件丢失就是丢失，否则有文件暂不可用就是暂不可用。
    @discardableResult
    public func checkHealth(of item: Item) throws -> ReferenceHealth? {
        referenceHealthAccess.lock()
        defer { referenceHealthAccess.unlock() }
        guard isStorageAvailable else { return nil }
        guard let item = try database.item(id: item.id) else { return nil }
        guard item.storage == .reference else { return nil }
        guard item.isStack else { return try checkFile(item) }
        for file in try database.files(in: item) { _ = try checkFile(file) }
        return try database.refreshReferenceStackHealth(item.id)
    }

    private func checkFile(_ item: Item) throws -> ReferenceHealth? {
        guard item.storage == .reference else { return nil }
        var file = item
        if let bookmark = item.bookmark, let resolved = try? FileBookmark.resolve(bookmark),
            FileManager.default.fileExists(atPath: resolved.url.path(percentEncoded: false))
        {
            let path = resolved.url.path(percentEncoded: false)
            // 比较时展开符号链接：书签解析出的路径会把 /var 写成 /private/var，这不算移动
            let isMoved =
                item.lastKnownPath.map {
                    URL(filePath: $0).resolvingSymlinksInPath() != resolved.url.resolvingSymlinksInPath()
                } ?? true
            if isMoved || resolved.isStale {
                // 同一磁盘内被移动或改名：书签已经找到新位置，记下来（PRD-02 §10「已跟踪」）
                file.lastKnownPath = path
                file.title = resolved.url.lastPathComponent
                file.bookmark = (try? FileBookmark.make(for: resolved.url)) ?? item.bookmark
            }
            file.health = .ok
        } else if let path = item.lastKnownPath, ContentStore.isOnUnmountedVolume(URL(filePath: path)) {
            file.health = .unavailable
        } else {
            file.health = .missing
        }
        // PRD-02 §10：不等待耗时复制持有的文件锁；在短事务内重新核对引用，避免旧快照覆盖转换或重新定位。
        return try database.updateReferenceHealth(file, checkedFrom: item)
    }

    /// 库中的引用条目在 App 启动时和之后每 6 小时检查一次（PRD-02 §10）。
    public func checkLibraryReferences() throws {
        for item in try database.referenceItems(in: .library) {
            try checkHealth(of: item)
        }
    }

    /// PRD-02 §10：磁盘挂载/卸载后刷新所有区域，包含暂存、剪贴板和文件堆。
    public func checkAllReferences() throws {
        for item in try database.referenceItems() {
            try checkHealth(of: item)
        }
    }

    // MARK: - 清理

    /// 清理的规则（PRD-02 §13）。
    public struct CleanupPolicy: Sendable, Equatable {
        /// 暂存闲置多久后清理（ST-11），nil 表示永不。
        public var shelfIdleLimit: TimeInterval? = 3 * 86_400
        /// 最近删除保留多久（ST-23）。
        public var recentlyDeletedRetention: TimeInterval = 30 * 86_400
        /// 暂存中删除的条目在这段时间内可以撤销（ST-14）。
        public var undoPeriod: TimeInterval = 3_600
        /// 导出到 outbox 的文件保留多久（ST-31）。
        public var exportRetention: TimeInterval = 86_400

        public init() {}

        /// 按用户的设置（PRD-02 §13）。调用前应先注册默认值（`Preferences.registerDefaults`）。
        public init(userDefaults: UserDefaults) {
            let idleDays = userDefaults.integer(forKey: Preferences.Key.shelfIdleDays)
            shelfIdleLimit = idleDays > 0 ? TimeInterval(idleDays) * 86_400 : nil
            recentlyDeletedRetention =
                TimeInterval(max(1, userDefaults.integer(forKey: Preferences.Key.recentlyDeletedDays))) * 86_400
        }
    }

    /// 定期清理：闲置的暂存（ST-11）、到期的最近删除（ST-23）、没有条目再使用的内容（ST-50）、旧的导出文件（ST-31）。
    public func cleanUp(_ policy: CleanupPolicy = CleanupPolicy(), now: Date = .now) throws {
        guard isStorageAvailable else { return }
        // ST-53：数据库通知可能早于文件回收；释放库锁后再通知存储页面重读磁盘。
        // 部分清理后抛错时也要刷新已经释放的空间。
        defer { NotificationCenter.default.post(name: Self.didCleanUp, object: database.writer) }
        try store.withExclusiveAccess { try cleanUpLocked(policy, now: now) }
        try database.pruneAgentActivity(now: now)
    }

    /// ST-53：定期清理或手动清理缓存结束（含部分失败），object 为同库的副本共用的 database.writer。
    public static let didCleanUp = Notification.Name("wdrop.Library.didCleanUp")

    private func cleanUpLocked(_ policy: CleanupPolicy, now: Date) throws {
        try database.purgeShelf(
            idleBefore: policy.shelfIdleLimit.map { now.addingTimeInterval(-$0) },
            deletedBefore: now.addingTimeInterval(-policy.undoPeriod))
        try database.purgeRecentlyDeleted(before: now.addingTimeInterval(-policy.recentlyDeletedRetention))
        try store.removeUnusedContent(keeping: database.blobHashesInUse())
        try store.removeExports(olderThan: now.addingTimeInterval(-policy.exportRetention))
    }
}
