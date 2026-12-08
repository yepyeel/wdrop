import AppKit
import Capture
import Core
import SwiftUI

/// 底部 Sheet 的内容（PRD-01 §3）：顶部栏和卡片区；晃动唤出或拖拽进入时切换为投放态（PRD-01 §7）。
struct SheetView: View {
    /// PRD-01 §3：顶部和左右的留白都在透明窗口内，让玻璃阴影能从面板边缘自然淡出。
    static let topShadowMargin: CGFloat = 16
    static let sideInset: CGFloat = 12
    private static let shape = UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24)
    /// 不透明度要大于 0 才能接收鼠标事件；2% 叠在玻璃下面看不出来。
    private static let hitTestFill = Color.black.opacity(0.02)

    @Bindable var model: SheetModel
    let cards: SheetCards
    let drop: DropModel
    let recorder: ClipboardRecorder
    let collections: CollectionList
    /// UP-03：有新版本时更多按钮显示红点，菜单中出现「更新版本」。
    let updates: UpdateState
    /// MW-01、D-63：打开管理窗口，设置也在其中。
    let onOpenManager: () -> Void
    let onInstallUpdate: () -> Void
    /// ST-14：清空暂存（可撤销）。
    var onClearShelf: () -> Void = {}
    /// MW-02：清空最近删除（先确认）。
    var onEmptyRecentlyDeleted: () -> Void = {}
    @FocusState private var isSearchFocused: Bool
    @State private var showsSaveFailure = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            Group {
                // SH-11：卸载卡片视图，释放其 @State 持有的图片、富文本和全文。
                if cards.isSuspended {
                    Color.clear
                } else {
                    content
                }
            }
            // PRD-01 §8：从屏幕底部滑入、向下滑出；开启「减弱动态效果」时改为淡入淡出
            .offset(y: model.isPresented || reduceMotion ? 0 : proxy.size.height)
            .opacity(model.isPresented || !reduceMotion ? 1 : 0)
        }
        // D-24：弹出时搜索框不占输入焦点，只在点击、⌘F 或直接打字时聚焦
        .onChange(of: model.searchFocusRequest) {
            isSearchFocused = true
        }
        .onChange(of: model.searchBlurRequest) {
            isSearchFocused = false
        }
        .onChange(of: isSearchFocused) { _, isFocused in
            model.isSearchFocused = isFocused
            if isFocused {
                model.searchDidFocus()
            }
        }
        // SH-11：短暂收起时保持最新；闲置释放后停止观察，重新打开时恢复。
        .task(id: observationRequest) {
            guard let request = observationRequest else { return }
            await cards.observe(request.filter)
        }
        .task(id: observationRequest) {
            guard let request = observationRequest else { return }
            await cards.observeFacets(request.filter)
        }
        .environment(\.cardSize, cards.cardSize)
        // SE-03：不同标签中的选项不同，切换标签时清除筛选
        .onChange(of: model.tab) {
            cards.filterSelection = .init()
        }
        // ST-24：正在看的集合被删除后回到「全部」
        .onChange(of: collections.summaries) {
            if case .collection(let id) = model.libraryView, collections.collection(id: id) == nil {
                model.showLibrary(.all)
            }
        }
        .alert("Can't Save · Recording Paused", isPresented: $showsSaveFailure) {
            Button("Retry Saving") { recorder.retryPendingSaves() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pending items are kept. Free up disk space or reconnect the storage, then retry.")
        }
    }

    private var filter: SheetCards.Filter {
        .init(tab: model.tab, libraryView: model.libraryView, query: model.query, filters: cards.filterSelection)
    }

    private struct ObservationRequest: Equatable {
        let filter: SheetCards.Filter
        let generation: Int
    }

    private var observationRequest: ObservationRequest? {
        cards.isSuspended ? nil : .init(filter: filter, generation: cards.contentGeneration)
    }

    private var content: some View {
        VStack(spacing: 0) {
            if let session = drop.session {
                DropModeView(drop: drop, session: session, collections: collections.recentlyUsed)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
            } else {
                topBar
                if cards.items.isEmpty {
                    if cards.hasLoaded { emptyState } else { Color.clear }
                } else {
                    CardRow(
                        cards: cards, isCommandHeld: model.isCommandHeld, tab: model.tab,
                        libraryView: model.libraryView, collections: collections)
                }
            }
        }
        .padding(.top, 14)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // 点击 Sheet 的空白处时搜索框失去焦点，没有内容时随之收起
        .contentShape(Rectangle())
        .onTapGesture {
            isSearchFocused = false
        }
        // 窗口是透明的，完全透明的像素会把鼠标事件交给后面的窗口。玻璃由系统绘制，空白处的像素可能完全透明，
        // 点击、悬停、滚动和拖拽都会穿透到后面的 App 和 Dock。铺一层看不出来的底色，整个 Sheet 都接收鼠标事件；
        // 留给阴影的边距在这层底色之外
        .background(Self.hitTestFill, in: Self.shape)
        .glassEffect(.regular, in: Self.shape)
        .padding(.horizontal, Self.sideInset)
        .padding(.top, Self.topShadowMargin)
    }

    /// 顶部栏（PRD-01 §3）：左侧搜索框，正中间区域标签，右侧筛选按钮（SE-03）和更多菜单。
    private var topBar: some View {
        HStack(spacing: 8) {
            SearchField(text: $model.query, prompt: "Search", isFocused: $isSearchFocused)
            if recorder.hasPendingSaveFailure {
                saveFailurePill
            } else if recorder.isPaused {
                pausedPill
            }
            Spacer(minLength: 0)
            FilterMenus(cards: cards, tab: model.tab)
            moreMenu
        }
        .frame(height: 30)
        // 区域标签在整条顶部栏的正中间，不随两侧按钮的宽度移动（D-25）；
        // U-02：多选 ≥ 2 项时平滑展示上下文批量条，不占用卡片区额外高度。
        .overlay {
            if cards.isMultipleSelection {
                multiSelectionBar
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
            } else {
                SheetTabBar(model: model, collections: collections, perform: cards.perform)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
            }
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.24, bounce: 0.2),
            value: cards.isMultipleSelection)
    }

    /// U-02、PRD-01 §6.3：多选上下文胶囊条，提示已选数量与常用操作，可点击也可直接按键。
    private var multiSelectionBar: some View {
        MultiSelectionBar(
            items: cards.selectedItems,
            isRecentlyDeleted: model.tab == .library && model.libraryView == .recentlyDeleted,
            perform: cards.perform,
            onClear: cards.clearMultipleSelection
        )
    }

    /// CB-17：保存失败时说明暂停原因，并提供重试入口。
    private var saveFailurePill: some View {
        Button {
            showsSaveFailure = true
        } label: {
            Label("Can't Save · Recording Paused", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .foregroundStyle(.orange)
                .background(Color.orange.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// CB-12：暂停期间在搜索框旁边提示，点击恢复。
    private var pausedPill: some View {
        Button {
            recorder.resume()
        } label: {
            Label("Recording Paused · Resume", systemImage: "pause.fill")
                .font(.system(size: 12, weight: .semibold))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .foregroundStyle(.orange)
                .background(Color.orange.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// UP-03：「更新版本」和更多按钮一样带红色角标。
    private var installUpdateTitle: AttributedString {
        var badge = AttributedString(UpdateState.badge)
        badge.foregroundColor = .red
        badge.font = .system(size: UpdateState.badgeFontSize)
        badge.baselineOffset = UpdateState.badgeBaselineOffset
        return AttributedString(String(localized: "Install Update")) + badge
    }

    /// 更多菜单（PRD-01 §3）：暂停剪贴板记录（CB-12）、打开管理窗口（MW-01）、设置。
    private var moreMenu: some View {
        Menu {
            Section("Clipboard History") {
                if recorder.hasPendingSaveFailure {
                    Button("Retry Saving") { recorder.retryPendingSaves() }
                }
                if recorder.isPaused {
                    Button("Resume Recording") { recorder.resume() }
                } else {
                    ForEach(ClipboardPauseOption.allCases, id: \.self) { option in
                        Button(String(localized: option.title)) { recorder.pause(for: option.duration) }
                    }
                }
            }
            if model.tab == .shelf, !cards.items.isEmpty {
                Divider()
                Button("Clear Shelf", action: onClearShelf)
            }
            if model.tab == .library, model.libraryView == .recentlyDeleted, !cards.items.isEmpty {
                Divider()
                Button("Empty Recently Deleted", role: .destructive, action: onEmptyRecentlyDeleted)
            }
            Divider()
            if updates.isUpdateAvailable {
                Button(action: onInstallUpdate) { Text(installUpdateTitle) }
                    .accessibilityLabel(Text("Install Update"))
            }
            Button("Manager & Settings", action: onOpenManager)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .hoverHighlight(in: Circle())
        .overlay(alignment: .topTrailing) {
            if updates.isUpdateAvailable {
                Circle()
                    .fill(.red)
                    .frame(width: 7, height: 7)
                    .offset(x: -2, y: 3)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel(Text("More"))
        .accessibilityValue(updates.isUpdateAvailable ? Text("Update Available") : Text(verbatim: ""))
    }

    /// 卡片区没有条目时的说明。
    private var emptyState: some View {
        let text = emptyStateText
        return VStack(spacing: 4) {
            Text(text.title)
                .font(.system(size: 14, weight: .semibold))
            Text(text.message)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .contentTransition(.opacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 20)
        .animation(.easeOut(duration: 0.2), value: model.tab)
        .animation(.easeOut(duration: 0.2), value: model.libraryView)
    }

    private var emptyStateText: (title: LocalizedStringKey, message: LocalizedStringKey) {
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            return ("No Results for “\(query)”", "Try a different keyword, or press ⇥ to switch tabs.")
        }
        if !cards.filterSelection.isEmpty {
            return ("No Matching Items", "Try removing a filter.")
        }
        switch (model.tab, model.libraryView) {
        case (.clipboard, _) where recorder.isAccessDenied:
            // CB-14
            return ("Clipboard Access Is Off", "Allow wdrop to read the clipboard in System Settings.")
        case (.clipboard, _):
            return ("No Clipboard History Yet", "Things you copy will appear here.")
        case (.shelf, _):
            return ("Shelf Is Empty", "While dragging files, shake the mouse to drop them here.")
        case (.library, .all):
            return ("Nothing Here Yet", "Select a card and press ⌘P to pin it to the library.")
        case (.library, .recentlyDeleted):
            return ("No Recently Deleted Items", "Items deleted from the library stay here for 30 days.")
        case (.library, .collection):
            return ("This Collection Is Empty", "Right-click a card and choose Add to Collection.")
        }
    }
}

/// U-02、PRD-01 §6.3（CB-25、CB-33、CB-34、MW-02）：多选上下文条。
///
/// 多选时它替换区域标签，所以沿用区域标签的结构：中性灰轨道（不描边、不着色）、2 pt 内边距和 26 pt 的同心胶囊，
/// 切换时看起来是同一个控件换了内容。已选数量放在白色胶囊中，和选中的标签一样表示当前状态；
/// 强调色只留在勾选图标上，和卡片左上角的选择序号呼应。动作文案在前，快捷键以无底框的符号紧随其后；
/// 悬停时显示和区域标签相同的浅灰底色，删除类动作为浅红。
private struct MultiSelectionBar: View {
    static let segmentHeight: CGFloat = 26
    private static let inset: CGFloat = 2

    let items: [Item]
    let isRecentlyDeleted: Bool
    let perform: (ItemCommand) -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            count
            if isRecentlyDeleted {
                MultiSelectionActionButton("Restore", keys: nil) {
                    perform(.restore(items))
                }
                MultiSelectionActionButton("Delete Permanently", keys: ["⌘", "⌫"], destructive: true) {
                    perform(.delete(items))
                }
            } else {
                MultiSelectionActionButton("Paste", keys: ["↩"]) {
                    perform(.paste(items, plainText: false))
                }
                if items.contains(where: { $0.zone != .library }) {
                    MultiSelectionActionButton("Pin", keys: ["⌘", "P"]) {
                        perform(.pin(items))
                    }
                }
                MultiSelectionActionButton("Delete", keys: ["⌘", "⌫"], destructive: true) {
                    perform(.delete(items))
                }
            }
            MultiSelectionClearButton(action: onClear)
        }
        .padding(Self.inset)
        .frame(height: Self.segmentHeight + Self.inset * 2)
        .background(Capsule().fill(Color.segmentTrack))
    }

    /// 已选数量：和选中的标签一样是白色胶囊，带一点投影。
    private var count: some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.accentColor)
                .accessibilityHidden(true)
            Text("^[\(items.count) item](inflect: true) selected")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: Self.segmentHeight)
        .background {
            Capsule()
                .fill(Color.segmentSelected)
                .shadow(color: .black.opacity(0.1), radius: 1, y: 1)
        }
    }
}

private struct MultiSelectionActionButton: View {
    let title: LocalizedStringKey
    let keys: [String]?
    let destructive: Bool
    let action: () -> Void
    @State private var isHovering = false

    private static let destructiveHover = Color(
        light: NSColor.systemRed.withAlphaComponent(0.1), dark: NSColor.systemRed.withAlphaComponent(0.2))

    init(
        _ title: LocalizedStringKey, keys: [String]?, destructive: Bool = false, action: @escaping () -> Void
    ) {
        self.title = title
        self.keys = keys
        self.destructive = destructive
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .fixedSize()
                if let keys {
                    HStack(spacing: 1) {
                        ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                            Text(verbatim: key)
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(destructive ? AnyShapeStyle(.red.opacity(0.7)) : AnyShapeStyle(.secondary))
                    .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .frame(height: MultiSelectionBar.segmentHeight)
            .background {
                Capsule().fill(isHovering ? (destructive ? Self.destructiveHover : .controlHover) : .clear)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.15), value: isHovering)
    }
}

private struct MultiSelectionClearButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: MultiSelectionBar.segmentHeight, height: MultiSelectionBar.segmentHeight)
        }
        .buttonStyle(.plain)
        .hoverHighlight(in: Circle())
        .help(Text("Clear Selection"))
        .accessibilityLabel(Text("Clear Selection"))
    }
}
