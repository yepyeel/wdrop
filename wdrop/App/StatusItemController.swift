import AppKit
import Capture
import KeyboardShortcuts
import Observation

/// 菜单栏图标和菜单（PRD-00 §7）：点击唤出 Sheet（SH-05），右键或按住 ⌃ 点击显示菜单（D-41）；
/// 文件和内容可以直接拖到图标上，放入暂存（ST-07）。
@Observable
final class StatusItemController: NSObject, NSMenuDelegate, NSWindowDelegate, NSDraggingDestination {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let recorder: ClipboardRecorder
    private let classification: ClassificationController
    private let sheet: SheetController
    private let updates: UpdateState
    private let agentAccess: AgentAccessController
    private let onOpenManager: () -> Void
    private let onInstallUpdate: () -> Void
    @ObservationIgnored private var visibilityObservation: NSKeyValueObservation?

    /// SH-10：由 AppKit 保存可见状态，沿用此图标原有的自动存储名称。
    var isVisible: Bool {
        get {
            access(keyPath: \.isVisible)
            return statusItem.isVisible
        }
        set {
            statusItem.isVisible = newValue
        }
    }

    init(
        recorder: ClipboardRecorder, classification: ClassificationController, sheet: SheetController,
        updates: UpdateState, agentAccess: AgentAccessController, onOpenManager: @escaping () -> Void,
        onInstallUpdate: @escaping () -> Void
    ) {
        self.recorder = recorder
        self.classification = classification
        self.sheet = sheet
        self.updates = updates
        self.agentAccess = agentAccess
        self.onOpenManager = onOpenManager
        self.onInstallUpdate = onInstallUpdate
        super.init()

        statusItem.behavior = .removalAllowed
        // SH-10：AppKit 会在开关改变或用户移除图标时发出通知，设置页读同一个状态。
        visibilityObservation = statusItem.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                self?.withMutation(keyPath: \.isVisible) {}
            }
        }
        menu.delegate = self
        if let button = statusItem.button {
            // SH-05、D-54：单色口袋由系统着色，适配菜单栏背景和选中状态。
            let image = NSImage(named: "MenuBarIcon")
            image?.size = NSSize(width: 20, height: 20)
            image?.isTemplate = true
            button.image = image
            // D-69：开发版和测试版的图标带颜色，同时运行时能和正式版区分开
            #if DEBUG
                button.image = image.map { Self.tinted($0, with: .systemOrange) }
            #elseif BETA
                button.image = image.map { Self.tinted($0, with: .systemPurple) }
            #endif
            button.setAccessibilityLabel(AppInfo.name)
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            // ST-07：图标所在的窗口接收拖拽，交给它的代理（这里）处理
            button.window?.registerForDraggedTypes(SheetContainerView.draggedTypes)
            button.window?.delegate = self
        }

        // CB-12：暂停期间菜单栏图标变灰，到时间自动恢复时也跟着变回来
        trackPausedState()
    }

    /// 应用当前的暂停状态，并在状态变化后再次应用。`Observations` 要 macOS 26，
    /// 这里用 macOS 14 起可用的 `withObservationTracking`，所有系统共用。
    private func trackPausedState() {
        let isPaused = withObservationTracking {
            recorder.isPaused || recorder.hasPendingSaveFailure
        } onChange: { [weak self] in
            // 在属性改变之前调用；回到主线程时新值已经写入，再读一次并重新登记。
            Task { @MainActor in self?.trackPausedState() }
        }
        statusItem.button?.appearsDisabled = isPaused
    }

    #if DEBUG || BETA
        /// 菜单栏不理会模板图的 `contentTintColor`，要显示颜色只能换成非模板图。
        private static func tinted(_ image: NSImage, with color: NSColor) -> NSImage {
            NSImage(size: image.size, flipped: false) { rect in
                image.draw(in: rect)
                color.set()
                rect.fill(using: .sourceIn)
                return true
            }
        }
    #endif

    // 每次打开时重建菜单，暂停状态总是最新的
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let sheetItem = NSMenuItem(
            title: String(localized: "Open Sheet"), action: #selector(openSheet), keyEquivalent: "")
        sheetItem.target = self
        sheetItem.setShortcut(for: .toggleSheet)
        menu.addItem(sheetItem)
        // PRD-00 §7、MW-01、D-63
        let managerItem = NSMenuItem(
            title: String(localized: "Manager & Settings"), action: #selector(openManager), keyEquivalent: "")
        managerItem.target = self
        menu.addItem(managerItem)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: String(localized: "Clipboard History")))
        if recorder.hasPendingSaveFailure {
            let failure = NSMenuItem(
                title: String(localized: "Can't Save · Recording Paused"), action: nil, keyEquivalent: "")
            failure.isEnabled = false
            failure.toolTip = String(
                localized: "Pending items are kept. Free up disk space or reconnect the storage, then retry.")
            menu.addItem(failure)
            let retry = NSMenuItem(
                title: String(localized: "Retry Saving"), action: #selector(retryPendingSaves), keyEquivalent: "")
            retry.target = self
            menu.addItem(retry)
        }
        if let pausedUntil = recorder.pausedUntil {
            if pausedUntil != .distantFuture {
                let info = NSMenuItem(
                    title: String(localized: "Paused until \(pausedUntil.formatted(date: .omitted, time: .shortened))"),
                    action: nil, keyEquivalent: "")
                info.isEnabled = false
                menu.addItem(info)
            }
            let resumeItem = NSMenuItem(
                title: String(localized: "Resume Recording"), action: #selector(resumeRecording), keyEquivalent: "")
            resumeItem.target = self
            menu.addItem(resumeItem)
        } else {
            for option in ClipboardPauseOption.allCases {
                let item = NSMenuItem(
                    title: String(localized: option.title), action: #selector(pauseRecording(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = option
                menu.addItem(item)
            }
        }

        // JV-06：打开了智能分类时显示状态
        if classification.status != .off {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: String(localized: "Smart Categories")))
            let status = NSMenuItem(
                title: String(localized: classification.status.title), action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
        }

        if agentAccess.isEnabled {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: String(localized: "Agent Access")))
            let status = NSMenuItem(title: agentAccess.statusText, action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            let stop = NSMenuItem(
                title: String(localized: "Turn Off Agent Access"), action: #selector(disableAgentAccess),
                keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }

        menu.addItem(.separator())
        // UP-03：有新版本时才显示，这一项带红色角标；菜单栏图标本身不提示
        if updates.isUpdateAvailable {
            let title = String(localized: "Install Update")
            let updateItem = NSMenuItem(title: title, action: #selector(installUpdate), keyEquivalent: "")
            let attributedTitle = NSMutableAttributedString(
                string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            attributedTitle.append(
                NSAttributedString(
                    string: UpdateState.badge,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: UpdateState.badgeFontSize),
                        .foregroundColor: NSColor.systemRed,
                        .baselineOffset: UpdateState.badgeBaselineOffset,
                    ]))
            updateItem.attributedTitle = attributedTitle
            updateItem.setAccessibilityLabel(title)
            updateItem.target = self
            menu.addItem(updateItem)
        }
        menu.addItem(
            NSMenuItem(
                title: String(localized: "Quit \(AppInfo.name)"),
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"
            ))
    }

    // 菜单打开时暂停全局快捷键，否则按键会积压到菜单关闭后才触发（KeyboardShortcuts 的要求）
    func menuWillOpen(_ menu: NSMenu) {
        KeyboardShortcuts.disable(KeyboardShortcuts.Name.sheetShortcuts)
    }

    func menuDidClose(_ menu: NSMenu) {
        KeyboardShortcuts.enable(KeyboardShortcuts.Name.sheetShortcuts)
        // 下次点击时又唤出 Sheet，而不是打开菜单
        statusItem.menu = nil
    }

    /// SH-05：点击唤出或收起 Sheet；D-41：右键或按住 ⌃ 点击时显示菜单。
    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
        } else {
            sheet.toggle()
        }
    }

    @objc private func openSheet() {
        sheet.show()
    }

    // MARK: - 拖入（ST-07）

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let operation = sheet.statusItemDragOperation(sender)
        statusItem.button?.highlight(!operation.isEmpty)
        return operation
    }

    func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sheet.statusItemDragOperation(sender)
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) {
        statusItem.button?.highlight(false)
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        statusItem.button?.highlight(false)
        return sheet.receiveStatusItemDrop(sender)
    }

    @objc private func disableAgentAccess() { agentAccess.requestEnabled(false) }

    @objc private func openManager() {
        onOpenManager()
    }

    @objc private func installUpdate() {
        onInstallUpdate()
    }

    @objc private func pauseRecording(_ sender: NSMenuItem) {
        guard let option = sender.representedObject as? ClipboardPauseOption else { return }
        recorder.pause(for: option.duration)
    }

    @objc private func resumeRecording() {
        recorder.resume()
    }

    @objc private func retryPendingSaves() {
        recorder.retryPendingSaves()
    }
}
