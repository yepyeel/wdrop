import AppKit
import Core
import Search
import SwiftUI

/// 顶部栏右侧的筛选按钮（PRD-01 §3、SE-03）：类型（菜单底部是存储方式）、分类、来源 App、时间。
/// 只列出当前结果中存在的选项，数量多的在前；选中某一项后按钮显示它的名称。
struct FilterMenus: View {
    @Bindable var cards: SheetCards
    let tab: SheetModel.Tab

    var body: some View {
        HStack(spacing: 2) {
            kindMenu
            // PRD-01 §3：没有任何条目带分类时不显示分类筛选
            if !cards.facets.categories.isEmpty || cards.filterSelection.category != nil {
                categoryMenu
            }
            sourceMenu
            timeMenu
        }
    }

    // MARK: - 类型和存储方式

    private var kindMenu: some View {
        let facets = cards.facets
        return FilterMenu(
            title: kindTitle, isActive: cards.filterSelection.kind != nil || cards.filterSelection.storage != nil
        ) {
            Toggle("All Types", isOn: clearing(\.kind, \.storage))
            Divider()
            ForEach(facets.kinds, id: \.value) { option in
                Toggle(isOn: choosing(\.kind, option.value)) { Text(option.value.title) }
                    .badge(option.count)
            }
            // SH-22：存储方式只用于文件类条目，剪贴板中没有
            if tab != .clipboard, !facets.storages.isEmpty {
                Section {
                    ForEach(facets.storages, id: \.value) { option in
                        Toggle(isOn: choosing(\.storage, option.value)) { StorageBadge.title(for: option.value) }
                            .badge(option.count)
                    }
                } header: {
                    Text(LocalizedStringResource("filter.storage", defaultValue: "Storage"))
                }
            }
        }
    }

    private var kindTitle: Text {
        if let kind = cards.filterSelection.kind { return Text(kind.title) }
        if let storage = cards.filterSelection.storage { return StorageBadge.title(for: storage) }
        return Text("Type")
    }

    // MARK: - 分类

    private var categoryMenu: some View {
        FilterMenu(
            title: cards.filterSelection.category.map { Text(CategoryName.title(for: $0)) } ?? Text("Category"),
            isActive: cards.filterSelection.category != nil
        ) {
            Toggle("All Categories", isOn: clearing(\.category))
            Divider()
            ForEach(cards.facets.categories, id: \.value) { option in
                Toggle(isOn: choosing(\.category, option.value)) { Text(CategoryName.title(for: option.value)) }
                    .badge(option.count)
            }
        }
    }

    // MARK: - 来源 App

    private var sourceMenu: some View {
        FilterMenu(title: sourceTitle, isActive: cards.filterSelection.sourceApp != nil) {
            Toggle("All Apps", isOn: clearing(\.sourceApp))
            Divider()
            ForEach(cards.facets.sourceApps, id: \.bundleID) { app in
                Toggle(isOn: choosing(\.sourceApp, app.bundleID)) {
                    Label {
                        Text(Self.name(of: app.bundleID, recorded: app.name))
                    } icon: {
                        if let icon = icon(for: app.bundleID) { Image(nsImage: icon) }
                    }
                }
                .badge(app.count)
            }
        }
    }

    private var sourceTitle: Text {
        guard let bundleID = cards.filterSelection.sourceApp else { return Text("Source") }
        let name = cards.facets.sourceApps.first { $0.bundleID == bundleID }?.name
        return Text(Self.name(of: bundleID, recorded: name))
    }

    private static func name(of bundleID: String, recorded name: String?) -> String {
        if bundleID == Item.otherDeviceSource { return String(localized: "Other Device") }
        return name ?? bundleID
    }

    /// 菜单中的图标按菜单项的高度缩小。
    private func icon(for bundleID: String) -> NSImage? {
        guard bundleID != Item.otherDeviceSource, let icon = cards.previews.appIcon(for: bundleID) else { return nil }
        let small = icon.copy() as? NSImage
        small?.size = NSSize(width: 16, height: 16)
        return small
    }

    // MARK: - 时间

    private var timeMenu: some View {
        FilterMenu(
            title: cards.filterSelection.time.map { Text($0.title) } ?? Text("Time"),
            isActive: cards.filterSelection.time != nil
        ) {
            Toggle("Any Time", isOn: clearing(\.time))
            Divider()
            ForEach(SheetCards.TimeRange.allCases, id: \.self) { range in
                Toggle(isOn: choosing(\.time, range)) { Text(range.title) }
            }
        }
    }

    // MARK: - 选择

    /// 单选：选中时设为这个值，再点一次取消。
    private func choosing<Value: Equatable>(
        _ keyPath: WritableKeyPath<SheetCards.FilterSelection, Value?>, _ value: Value
    ) -> Binding<Bool> {
        Binding {
            cards.filterSelection[keyPath: keyPath] == value
        } set: { isOn in
            cards.filterSelection[keyPath: keyPath] = isOn ? value : nil
        }
    }

    /// 「全部」：没有选择时打勾，点击时清除这几项。
    private func clearing<A, B>(
        _ first: WritableKeyPath<SheetCards.FilterSelection, A?>,
        _ second: WritableKeyPath<SheetCards.FilterSelection, B?>
    ) -> Binding<Bool> {
        Binding {
            cards.filterSelection[keyPath: first] == nil && cards.filterSelection[keyPath: second] == nil
        } set: { _ in
            cards.filterSelection[keyPath: first] = nil
            cards.filterSelection[keyPath: second] = nil
        }
    }

    private func clearing<A>(_ keyPath: WritableKeyPath<SheetCards.FilterSelection, A?>) -> Binding<Bool> {
        clearing(keyPath, keyPath)
    }
}

/// 一个筛选按钮：文字和向下的箭头，没有背景（设计稿 `.fbtn`）；有选择时用强调色。
private struct FilterMenu<Content: View>: View {
    let title: Text
    let isActive: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) {
            HStack(spacing: 3) {
                title
                    .lineLimit(1)
                    .frame(maxWidth: 120)
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
            .foregroundStyle(isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(isActive ? Color.accentColor.opacity(0.14) : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .hoverHighlight(in: Capsule(), isEnabled: !isActive)
    }
}

extension ItemKind {
    /// 筛选菜单中类型的名称（PRD-00 §8.3）。
    var title: LocalizedStringResource {
        switch self {
        case .image: LocalizedStringResource("kind.image", defaultValue: "Images")
        case .video: LocalizedStringResource("kind.video", defaultValue: "Videos")
        case .audio: LocalizedStringResource("kind.audio", defaultValue: "Audio")
        case .pdf: LocalizedStringResource("kind.pdf", defaultValue: "PDFs")
        case .document: LocalizedStringResource("kind.document", defaultValue: "Documents")
        case .spreadsheet: LocalizedStringResource("kind.spreadsheet", defaultValue: "Spreadsheets")
        case .presentation: LocalizedStringResource("kind.presentation", defaultValue: "Presentations")
        case .code: LocalizedStringResource("kind.code", defaultValue: "Code")
        case .archive: LocalizedStringResource("kind.archive", defaultValue: "Archives")
        case .installer: LocalizedStringResource("kind.installer", defaultValue: "Installers")
        case .app: LocalizedStringResource("kind.app", defaultValue: "Apps")
        case .folder: LocalizedStringResource("kind.folder", defaultValue: "Folders")
        case .text: LocalizedStringResource("kind.text", defaultValue: "Text")
        case .richText: LocalizedStringResource("kind.richText", defaultValue: "Rich Text")
        case .link: LocalizedStringResource("kind.link", defaultValue: "Links")
        case .color: LocalizedStringResource("kind.color", defaultValue: "Colors")
        case .file: LocalizedStringResource("kind.file", defaultValue: "Other Files")
        }
    }
}
