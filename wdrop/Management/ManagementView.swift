import Capture
import Core
import Search
import SwiftUI

/// 管理窗口的内容（PRD-01 §9）：内容管理和设置各有自己的侧边栏，共用一个窗口（D-61）。
struct ManagementView: View {
    @Bindable var model: ManagementModel
    let classification: ClassificationController
    let updates: UpdateState
    let statusItem: StatusItemController
    let recorder: ClipboardRecorder
    let agentAccess: AgentAccessController
    let onOpenAccessibilityGuide: () -> Void

    var body: some View {
        NavigationSplitView {
            ManagementSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
        } detail: {
            switch model.section {
            case .settings(let page):
                SettingsDetail(
                    page: page, model: model, classification: classification, updates: updates, statusItem: statusItem,
                    recorder: recorder, agentAccess: agentAccess,
                    onOpenAccessibilityGuide: onOpenAccessibilityGuide
                )
                .modifier(KeepsToolbar())
            default:
                ItemBrowser(model: model)
            }
        }
        .navigationTitle(title)
        .background {
            ManagementTitlebarAppearance(
                isTransparent: model.area == .settings, hidesTitle: KeepsToolbar.hidesWindowTitle(model.area)
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        // 窗口打开时才观察数据库
        .task(id: model.contentGeneration) {
            guard model.isWindowOpen else { return }
            await model.observeCategories()
        }
        // U-07：侧边栏各区域条目计数。
        .task(id: model.contentGeneration) {
            guard model.isWindowOpen else { return }
            await model.observeSidebarCounts()
        }
        .onChange(of: model.collections.summaries) {
            model.collectionsDidChange()
        }
    }

    private var title: Text {
        switch model.section {
        case .library, nil: Text("All Items")
        case .collection: Text(verbatim: model.currentCollection?.name ?? "")
        case .category(let key): Text(CategoryName.title(for: key))
        case .recentlyDeleted: Text("Recently Deleted")
        case .clipboard: Text("Clipboard History")
        case .settings(let page): Text(page.title)
        }
    }
}

/// 没有工具栏按钮的页面（设置的各页）也保留工具栏：放一个看不见的间隔，窗口顶部的高度不随区域变化。
/// 设置页的名称显示在页面里（D-61），工具栏上不再重复；窗口本身的标题不变。
private struct KeepsToolbar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            content
                .toolbar {
                    ToolbarSpacer(.flexible)
                }
                .toolbar(removing: .title)
        } else {
            // D-107：macOS 14、15 用一个看不见的工具栏项占位；工具栏上的标题由窗口的 titleVisibility 控制，
            // 见 hidesWindowTitle。
            content
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    /// macOS 14、15 没有 `.toolbar(removing: .title)`：设置各页隐藏窗口标题，内容管理各页仍显示当前位置的名称。
    /// macOS 26 起为 nil，窗口标题交给 SwiftUI，不去改它。
    static func hidesWindowTitle(_ area: ManagementModel.Area) -> Bool? {
        if #available(macOS 26, *), !LegacyUI.isForced { return nil }
        return area == .settings
    }
}

/// 一页设置（D-61）。
private struct SettingsDetail: View {
    let page: SettingsPage
    let model: ManagementModel
    let classification: ClassificationController
    let updates: UpdateState
    let statusItem: StatusItemController
    let recorder: ClipboardRecorder
    let agentAccess: AgentAccessController
    let onOpenAccessibilityGuide: () -> Void

    var body: some View {
        switch page {
        case .general: GeneralSettingsView(updates: updates, statusItem: statusItem)
        case .sheet: SheetSettingsView()
        case .clipboard: ClipboardSettingsView(database: model.database, recorder: recorder)
        case .shelfAndLibrary: StorageSettingsView { model.section = .settings(.storage) }
        case .storage: StorageView(model: model)
        case .privacy: PrivacySettingsView(onOpenAccessibilityGuide: onOpenAccessibilityGuide)
        case .classification:
            ClassificationSettingsView(
                controller: classification, database: model.database,
                redirect: model.settingsRedirect?.target == .classification ? model.settingsRedirect : nil,
                onReturnFromRedirect: { model.returnFromSettingsRedirect() },
                onDismissRedirect: { model.dismissSettingsRedirect() }
            ) {
                model.redirectToSettings(
                    .models, from: .classification,
                    message: "Configure a decision model before turning on Smart Categories.")
            }
        case .categories:
            CategoriesSettingsView(controller: classification, database: model.database) { page, message in
                model.redirectToSettings(page, from: .categories, message: message)
            }
        case .models:
            ModelsSettingsView(
                controller: classification,
                redirect: model.settingsRedirect?.target == .models ? model.settingsRedirect : nil,
                onReturnFromRedirect: { model.returnFromSettingsRedirect() },
                onDismissRedirect: { model.dismissSettingsRedirect() })
        case .agentAccess:
            AgentAccessSettingsView(access: agentAccess, isWindowOpen: model.isWindowOpen) {
                guard model.isWindowOpen else { return }
                model.actions.showToast("Configuration saved. Reopen the session or restart the client to apply it.")
            }
        }
    }
}
