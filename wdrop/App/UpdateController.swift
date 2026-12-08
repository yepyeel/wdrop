import AppKit
import OSLog
import Sparkle
import Storage

/// 软件更新（PRD-00 §13.1、D-65）。Sparkle 负责检查、下载、校验和替换 App，这里决定怎么提醒和什么时候重启。
final class UpdateController: NSObject {
    /// 界面读取的状态。是否自动检查保存在 Sparkle 自己的设置项中，这里只是同步一份。
    let state = UpdateState()

    private let library: Library
    private let agentAccess: AgentAccessController
    private lazy var updater = SPUUpdater(
        hostBundle: .main, applicationBundle: .main,
        userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: self), delegate: self)
    private var observations: [NSKeyValueObservation] = []
    private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Update")

    #if DEBUG || BETA
        /// 开发版和测试版不联网检查，否则会被更新成正式版（D-69）。
        /// 要测试更新时用 `defaults write com.yepyeel.wdrop.dev SUFeedURL …` 指向测试用的更新清单。
        private static let startsUpdater = UserDefaults.standard.string(forKey: "SUFeedURL") != nil
    #else
        private static let startsUpdater: Bool = {
            let configured = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
            let overridden = UserDefaults.standard.string(forKey: "SUFeedURL")
            return !(overridden ?? configured ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }()
    #endif

    init(library: Library, agentAccess: AgentAccessController) {
        self.library = library
        self.agentAccess = agentAccess
        super.init()
        state.showUpdate = { [weak self] in self?.showUpdate() }
        state.onAutomaticallyChecksChange = { [weak self] isOn in
            guard let self, updater.automaticallyChecksForUpdates != isOn else { return }
            updater.automaticallyChecksForUpdates = isOn
        }
        // 这两个属性只在主线程变化（SPUUpdater.h）
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncWithUpdater() }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncWithUpdater() }
            },
        ]
        guard Self.startsUpdater else { return }
        do {
            try updater.start()
        } catch {
            logger.error("start updater failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func syncWithUpdater() {
        state.canCheckForUpdates = updater.canCheckForUpdates
        state.automaticallyChecks = updater.automaticallyChecksForUpdates
    }

    func showUpdate() {
        logger.notice("show update")
        // Sheet 是非激活面板，它是 key window 时普通的 activate() 会被系统拒绝（architecture.md「验证结论」）
        NSApp.activate(ignoringOtherApps: true)
        updater.checkForUpdates()
    }

    @concurrent
    private static func waitForFileOperations(_ library: Library) async {
        library.waitForFileOperations()
    }

    #if DEBUG
        /// 不连接更新服务器，直接显示或收起提醒（UP-03）。
        func debugSetUpdateAvailable(_ isAvailable: Bool) {
            state.isUpdateAvailable = isAvailable
        }
    #endif
}

extension UpdateController: SPUUpdaterDelegate {
    /// UP-03：只有跳过才收起提醒。选「稍后」后提醒保留，否则用户找不到安装入口。
    func updater(
        _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        switch choice {
        case .dismiss:
            self.state.isUpdateAvailable = true
        case .skip:
            self.state.isUpdateAvailable = false
        case .install:
            break
        @unknown default:
            break
        }
    }

    /// 更新清单上已经没有这个版本。检查失败不会走到这里，提醒保留，用户可以再试。
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        state.isUpdateAvailable = false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        agentAccess.updateDidEnd()
    }

    /// UP-05：重启前等文件操作结束。没有进行中的操作时不用等，立即继续。
    func updater(
        _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        let library = library
        logger.notice("relaunch waits for file operations")
        Task {
            await agentAccess.prepareForUpdate()
            await Self.waitForFileOperations(library)
            logger.notice("relaunch continues")
            installHandler()
        }
        return true
    }
}

extension UpdateController: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// UP-03：定时检查发现新版本时不弹窗。用户手动检查时不会走到这里，由 Sparkle 直接显示。
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        if !handleShowingUpdate {
            self.state.isUpdateAvailable = true
        }
    }
}
