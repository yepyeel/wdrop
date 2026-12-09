import AppKit
import Capture
import Core
import Extraction
import OSLog
import Storage

/// App 启动时创建的服务，持有各模块的对象，传给界面使用（dev-guide「状态与数据流」）。
final class AppServices {
    let database: AppDatabase
    /// 暂存与库的文件操作（PRD-02）。
    let library: Library
    private let referenceHealth: ReferenceHealthMonitor
    let clipboardRecorder: ClipboardRecorder
    /// 智能分类（PRD-03）。
    let classification: ClassificationController
    let agentAccess: AgentAccessController
    /// 打开磁盘上的数据库失败时的错误。这时改用内存中的数据库，条目在退出后不会保留。
    let databaseError: (any Error)?

    nonisolated private static let logger = Logger(subsystem: AppIdentity.bundleID, category: "App")
    private var settingsObserver: (any NSObjectProtocol)?
    private var maintenance: Task<Void, Never>?
    private var extraction: Task<Void, Never>?
    /// SE-07：图片文字识别，比正文提取更耗资源，用较低的优先级。
    private var recognition: Task<Void, Never>?
    /// CB-09：获取链接标题，只在设置打开时运行。
    private var linkMetadata: (since: Date, ignoredApps: Set<String>, task: Task<Void, Never>)?
    /// 后台任务已经开始（App 启动完成）。
    private var isStarted = false
    private var cleanupPolicy = Library.CleanupPolicy(userDefaults: .standard)
    /// 定期清理和检查引用的间隔（PRD-02 §10：每 6 小时）。
    private static let maintenanceInterval: Duration = .seconds(6 * 3_600)

    init() {
        Preferences.registerDefaults()
        library = Library.open(at: .standard)
        referenceHealth = ReferenceHealthMonitor(library: library)
        database = library.database
        databaseError = library.databaseError
        if let error = databaseError {
            Self.logger.fault("open database failed: \(error.localizedDescription, privacy: .public)")
        }
        clipboardRecorder = ClipboardRecorder(
            database: database, ownBundleID: AppInfo.bundleIdentifier,
            policy: ClipboardPolicy(userDefaults: .standard),
            pendingDirectory: databaseError == nil ? library.store.paths.clipboardPending : nil)
        if databaseError == nil {
            let paths = library.store.paths
            let recorderDatabase = database
            clipboardRecorder.onHistoryDidTrim = {
                await PreviewLoader.reconcileDiskThumbnails(in: paths, database: recorderDatabase)
            }
        }
        clipboardRecorder.isEnabled = UserDefaults.standard.bool(forKey: Preferences.Key.recordsClipboard)
        classification = ClassificationController(library: library)
        agentAccess = AgentAccessController(library: library)

        // 设置中的值改变后立即生效，不用重启
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applySettings()
            }
        }
    }

    /// 启动时和之后每 6 小时在后台清理（ST-11、ST-23、ST-50、ST-31），并检查库中的引用（PRD-02 §10）。
    /// 文件的正文摘录随时在后台补写（SE-02），图片中的文字也在后台识别（SE-07）；
    /// 打开设置后，链接的网页标题也在后台获取（CB-09）。
    func startMaintenance() {
        guard !isStarted else { return }
        isStarted = true
        // CB-09：只用到数据库，内容库不可用时也能获取
        updateLinkMetadata()
        guard library.isStorageAvailable else { return }
        let library = library
        let extractionService = ExtractionService(library: library)
        extraction = Task { await extractionService.run() }
        let recognitionService = TextRecognitionService(library: library)
        recognition = Task(priority: .utility) { await recognitionService.run() }
        maintenance = Task {
            while !Task.isCancelled {
                await Self.maintain(library, policy: Library.CleanupPolicy(userDefaults: .standard))
                try? await Task.sleep(for: Self.maintenanceInterval)
            }
        }
    }

    @concurrent
    private static func maintain(_ library: Library, policy: Library.CleanupPolicy) async {
        guard library.isStorageAvailable else { return }
        do {
            try library.cleanUp(policy)
            await PreviewLoader.reconcileDiskThumbnails(in: library.store.paths, database: library.database)
            try library.checkLibraryReferences()
        } catch {
            logger.error("maintenance failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func applySettings() {
        // 改小暂存的闲置时间或最近删除的保留时间后，立即按新的规则清理
        let cleanupPolicy = Library.CleanupPolicy(userDefaults: .standard)
        if cleanupPolicy != self.cleanupPolicy {
            self.cleanupPolicy = cleanupPolicy
            let library = library
            Task { await Self.maintain(library, policy: cleanupPolicy) }
        }
        let policy = ClipboardPolicy(userDefaults: .standard)
        if clipboardRecorder.policy != policy {
            clipboardRecorder.policy = policy
        }
        let isEnabled = UserDefaults.standard.bool(forKey: Preferences.Key.recordsClipboard)
        if clipboardRecorder.isEnabled != isEnabled {
            clipboardRecorder.isEnabled = isEnabled
        }
        // 配置没有变化时不会重新开始
        classification.apply()
        agentAccess.apply()
        updateLinkMetadata()
    }

    /// CB-09、D-13：只有打开「获取链接标题」后才访问链接；关闭后立即停止。忽略的 App 变化后重新开始。
    private func updateLinkMetadata() {
        let defaults = UserDefaults.standard
        guard isStarted, defaults.bool(forKey: Preferences.Key.fetchesLinkTitles) else {
            linkMetadata?.task.cancel()
            linkMetadata = nil
            return
        }
        let since = Date(timeIntervalSince1970: defaults.double(forKey: Preferences.Key.fetchesLinkTitlesSince))
        let ignoredApps = clipboardRecorder.policy.ignoredApps
        if let linkMetadata, linkMetadata.since == since, linkMetadata.ignoredApps == ignoredApps { return }
        linkMetadata?.task.cancel()
        let service = LinkMetadataService(database: database, since: since, ignoredApps: ignoredApps)
        linkMetadata = (since, ignoredApps, Task { await service.run() })
    }

    /// 数据库打不开时告诉用户：这次记录的内容不会保存。
    func reportDatabaseErrorIfNeeded() {
        guard let databaseError else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        if databaseError is AppDatabase.NewerVersionError {
            // UP-06：用户装回了旧版本，原来的数据没有动，装回新版本就能看到
            alert.messageText = String(localized: "Your data is from a newer version of wdrop")
            alert.informativeText = String(
                localized:
                    "Install the latest version to use it. Your data is untouched, but items added now won't be saved after wdrop quits."
            )
        } else {
            alert.messageText = String(localized: "wdrop couldn't open its database")
            alert.informativeText =
                String(localized: "Items won't be saved after wdrop quits. Try restarting wdrop.")
                + "\n\n" + databaseError.localizedDescription
        }
        NSApp.activate()
        alert.runModal()
    }
}
