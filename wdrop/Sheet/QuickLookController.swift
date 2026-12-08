import AppKit
import Core
import GRDB
import Observation
import SwiftUI

/// SH-12：快速查看独立于底部栏，打开时主动聚焦；系统窗口操作融合进原有的顶部区域。
final class QuickLookController: NSObject, NSWindowDelegate {
    @Observable
    final class State {
        var item: Item?
        var isPresented = false
        var isTitlebarHovered = false
    }

    private(set) var window: NSWindow?
    private(set) var isChangingFullScreen = false
    let state = State()
    /// SH-11、SH-12：只供当前窗口使用，不被底部栏的闲置回收停止。
    let previews: PreviewLoader
    private let cards: SheetCards
    private var selectionGeneration = 0
    private var followsSelection = false
    private var itemObservation: Task<Void, Never>?
    private var keyMonitor: Any?
    private var titlebarHover: QuickLookTitlebarHoverView?
    private var previousApplication: NSRunningApplication?

    var onOpen: (Item) -> Void = { _ in }

    init(cards: SheetCards) {
        self.cards = cards
        previews = PreviewLoader(library: cards.library)
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification, object: NSApp)
    }

    var isShown: Bool { state.isPresented }
    var isMiniaturized: Bool { window?.isMiniaturized == true }

    func show(
        _ item: Item, on screen: NSScreen?, aboveSheetHeight sheetHeight: CGFloat, followsSheetSelection: Bool = true
    ) {
        rememberPreviousApplication()
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: QuickLookView.size),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.acceptsMouseMovedEvents = true
            window.collectionBehavior = [.fullScreenPrimary]
            window.delegate = self
            if let screen = screen ?? NSScreen.withMouse {
                let visible = screen.visibleFrame
                var frame = window.frame
                frame.size.width = min(frame.width, visible.width)
                frame.size.height = min(frame.height, visible.height)
                frame.origin.x = visible.midX - frame.width / 2
                frame.origin.y = max(
                    visible.minY, min(screen.frame.minY + sheetHeight + 12, visible.maxY - frame.height))
                window.setFrame(frame, display: false)
            }
            self.window = window
        }
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !isShown {
            previews.resumeLoading()
            state.isPresented = true
            let host = NSHostingController(
                rootView: QuickLookView(
                    state: state, previews: previews, onOpen: { [weak self] in self?.onOpen($0) }))
            // SH-12：从 SwiftUI 的最小布局生成窗口约束，单独设置 contentMinSize 会被自动布局忽略。
            host.sizingOptions = [.minSize]
            host.sceneBridgingOptions = [.toolbars]
            let frame = window.frame
            window.contentViewController = host
            installTitlebarHover(in: host.view, window: window)
            // SH-12：工具栏桥接会按初始内容调整窗口，恢复首次尺寸或用户上次调整的位置和大小。
            window.setFrame(frame, display: false)
            installKeyMonitor()
        }
        present(item)
        guard isShown else { return }
        if followsSheetSelection { followSelection() } else { stopFollowingSelection() }
        // SH-12：快速查看是用户明确打开的窗口，立即交出底部栏焦点，鼠标和键盘可直接操作预览。
        activate(window)
    }

    /// SH-12：空格只恢复已有内容，不跟随底部栏重开时重置的选择，也不重建缩放视图。
    func restoreMiniaturizedWindow() {
        guard isShown, let window, window.isMiniaturized else { return }
        rememberPreviousApplication()
        stopFollowingSelection()
        window.deminiaturize(nil)
        activate(window)
    }

    private func rememberPreviousApplication() {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
            frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previousApplication = frontmost
        }
    }

    private func activate(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func applicationDidResignActive() {
        // SH-08、SH-12：用户已经切到别的应用，关闭预览时不再跳回更早的应用。
        previousApplication = nil
    }

    private func restorePreviousApplication() {
        defer { previousApplication = nil }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let previousApplication, !previousApplication.isTerminated, NSApp.isActive,
            frontmost == ProcessInfo.processInfo.processIdentifier
                || frontmost == previousApplication.processIdentifier,
            NSApp.keyWindow == nil || NSApp.keyWindow === window,
            !NSApp.windows.contains(where: {
                $0 !== window && $0.isVisible && !$0.isMiniaturized && $0.canBecomeKey
                    && !$0.styleMask.contains(.nonactivatingPanel)
            })
        else { return }
        // SH-08、CB-21：只有独立预览仍占前台、且没有其他应用窗口可接手时才交还焦点。
        NSApp.yieldActivation(to: previousApplication)
        previousApplication.activate(from: .current, options: [])
    }

    /// SH-12：Sheet 收起、切换投放态或闲置清空列表时，保留当前条目。
    func stopFollowingSelection() {
        followsSelection = false
        selectionGeneration &+= 1
    }

    func followSelection() {
        stopFollowingSelection()
        guard isShown, !isMiniaturized else { return }
        followsSelection = true
        observeSelection(generation: selectionGeneration)
    }

    private func observeSelection(generation: Int) {
        guard followsSelection, isShown, generation == selectionGeneration else { return }
        let selected = withObservationTracking {
            cards.selectedItem
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeSelection(generation: generation) }
        }
        if let selected { present(selected) }
    }

    private func present(_ item: Item) {
        let id = item.id
        // SH-12：查看窗口只显示完整记录。卡片后续更新时，由这里的单条观察刷新。
        guard state.item?.id != id else { return }
        guard let current = try? previews.database.item(id: id) else {
            hide()
            return
        }
        previews.releaseLargePreviews()
        previews.beginLargePreview()
        state.item = current
        window?.title = current.title.isEmpty ? String(localized: "View Item") : current.title
        itemObservation?.cancel()
        let database = previews.database
        // SH-12：底部栏停止观察后，仍只观察正在查看的一条记录，支持编辑、改名和删除。
        itemObservation = Task { [weak self] in
            do {
                for try await updated in database.observeItem(id: id) {
                    guard !Task.isCancelled, let self, self.isShown, self.state.item?.id == id else { return }
                    guard let updated else {
                        self.hide()
                        return
                    }
                    self.state.item = updated
                    self.window?.title = updated.title.isEmpty ? String(localized: "View Item") : updated.title
                }
            } catch is CancellationError {
            } catch {
                // 已显示的内容继续可读；下次打开时重新读取。
            }
        }
    }

    func hide() {
        guard isShown else { return }
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        isChangingFullScreen = false
        stopFollowingSelection()
        itemObservation?.cancel()
        itemObservation = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        titlebarHover?.reset()
        titlebarHover?.removeFromSuperview()
        titlebarHover = nil
        state.isPresented = false
        state.item = nil
        // SH-12、D-95：同步拆除视图，释放缩放视图/系统预览及缓存；取消的结果不能填回。
        window?.contentViewController = nil
        window?.contentView = nil
        window?.toolbar = nil
        previews.releaseIdleCaches()
        restorePreviousApplication()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        isChangingFullScreen = true
        titlebarHover?.reset()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isChangingFullScreen = false
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        isChangingFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isChangingFullScreen = false
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        isChangingFullScreen = false
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        isChangingFullScreen = false
    }

    func windowDidResignKey(_ notification: Notification) {
        titlebarHover?.reset()
    }

    func windowWillMiniaturize(_ notification: Notification) {
        stopFollowingSelection()
        titlebarHover?.reset()
    }

    private func installTitlebarHover(in contentView: NSView, window: NSWindow) {
        guard let layoutGuide = window.contentLayoutGuide, let frameView = contentView.superview else { return }
        let hover = QuickLookTitlebarHoverView { [weak self] isHovered in
            self?.state.isTitlebarHovered = isHovered
        }
        hover.translatesAutoresizingMaskIntoConstraints = false
        // 跟随系统标题区放在内容上方、原生工具栏下方，不参与 SwiftUI 内容子视图的重排。
        frameView.addSubview(hover, positioned: .above, relativeTo: contentView)
        NSLayoutConstraint.activate([
            hover.topAnchor.constraint(equalTo: contentView.topAnchor),
            hover.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            hover.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            NSLayoutConstraint(
                item: hover, attribute: .bottom, relatedBy: .equal,
                toItem: layoutGuide, attribute: .top, multiplier: 1, constant: 0),
        ])
        titlebarHover = hover
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "m" {
                self.window?.performMiniaturize(nil)
                return nil
            }
            if modifiers.isEmpty && event.keyCode == 53 {
                // SH-12：Esc 优先退出全屏；动画期间和长按重复事件不能继续把预览关闭。
                guard !self.isChangingFullScreen, !event.isARepeat else { return nil }
                if let window = self.window, window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                } else {
                    self.hide()
                }
                return nil
            }
            if (modifiers.isEmpty && event.keyCode == 49)
                || (modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w")
            {
                self.hide()
                return nil
            }
            return event
        }
    }
}
