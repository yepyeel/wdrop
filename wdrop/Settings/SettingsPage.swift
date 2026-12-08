import SwiftUI

/// 设置的各页（PRD-00 §7、D-61）：在窗口的「设置」区域中按用途分组，⌘, 打开上次看的一页。
/// 存储空间页面（MW-04）也是一页表单，放在这里，和「暂存与库」挨着。
enum SettingsPage: String, CaseIterable, Hashable {
    /// 开机启动和版本（原来的「关于」）。
    case general
    /// 快捷键、弹出时的标签和卡片尺寸、收起的时机。
    case sheet
    /// 记录和保留剪贴板历史。
    case clipboard
    /// 暂存的清理、钉住到库的规则、最近删除。
    case shelfAndLibrary
    /// 存储空间（MW-04、ST-53）：占用和清理建议。
    case storage
    /// 权限、敏感内容、忽略的 App、联网。
    case privacy
    /// 智能分类的服务和范围（PRD-03 §4）。
    case classification
    /// 类目列表和 AI 整理类目（PRD-03 §6、JV-13）。
    case categories
    /// 决策模型和通用模型的服务、API Key 和模型（D-85、D-86）。
    case models
    /// 本机 Agent 接入、授权和活动（PRD-05、D-99）。
    case agentAccess

    enum Group: CaseIterable, Hashable {
        case application, content, privacy, ai

        var title: LocalizedStringResource {
            switch self {
            case .application: LocalizedStringResource("settings.group.application", defaultValue: "Application")
            case .content: LocalizedStringResource("settings.group.content", defaultValue: "Content & Storage")
            case .privacy: LocalizedStringResource("settings.group.privacy", defaultValue: "Privacy")
            // D-86：和 AI 有关的设置集中在这一组
            case .ai: LocalizedStringResource("settings.group.ai", defaultValue: "AI")
            }
        }

        var pages: [SettingsPage] { SettingsPage.allCases.filter { $0.group == self } }
    }

    var group: Group {
        switch self {
        case .general, .sheet: .application
        case .clipboard, .shelfAndLibrary, .storage: .content
        case .privacy: .privacy
        case .classification, .categories, .models, .agentAccess: .ai
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .general: "General"
        case .sheet: "Sheet"
        case .clipboard: "Clipboard"
        case .shelfAndLibrary: "Shelf & Library"
        // 和「存储方式」菜单的「存储」区分开
        case .storage: LocalizedStringResource("sidebar.storage", defaultValue: "Storage")
        case .privacy: "Privacy & Permissions"
        case .classification: "Smart Categories"
        // 和内容管理侧边栏的「分类」区分开
        case .categories: LocalizedStringResource("settings.page.categories", defaultValue: "Category List")
        case .models: "Models"
        case .agentAccess: "Agent Access"
        }
    }

    /// 页面名称下面的一行说明（D-61）。
    var summary: LocalizedStringResource {
        switch self {
        case .general: "Startup, the menu bar icon and updates."
        case .sheet: "Shortcuts, how the Sheet opens and when it closes."
        case .clipboard: "What gets recorded and how long it's kept."
        case .shelfAndLibrary: "Cleanup rules for the Shelf and how the Library keeps items."
        case .storage: "The space wdrop uses on this Mac."
        case .privacy: "Permissions, sensitive content and when wdrop connects to the internet."
        case .classification: "Let a decision model sort new items into categories."
        case .categories: "The categories items can be sorted into."
        case .models: "The services behind Smart Categories and Suggest Categories."
        case .agentAccess: "Let AI agents on this Mac read and organize your items over MCP."
        }
    }

    /// 侧边栏符号，和侧边栏中其他位置的图标是同一种样式（D-61）。
    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .sheet: "menubar.dock.rectangle"
        case .clipboard: "doc.on.clipboard"
        case .shelfAndLibrary: "tray.full"
        case .storage: "internaldrive"
        case .privacy: "hand.raised"
        case .classification: "sparkles"
        case .categories: "list.bullet.rectangle"
        case .models: "cpu"
        case .agentAccess: "app.connected.to.app.below.fill"
        }
    }
}
