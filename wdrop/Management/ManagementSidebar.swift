import Core
import Search
import SwiftUI

/// 管理窗口的侧边栏（MW-01、D-61）：区域切换固定在顶部，不会被集合或分类挤出可见范围；下面只显示当前区域的导航。
/// 导航行自己绘制：选中的一行是强调色的浅底，不用系统的实心选中样式。
struct ManagementSidebar: View {
    @Bindable var model: ManagementModel
    @AppStorage("management.categoriesExpanded") private var isCategoriesExpanded = true
    /// 点过导航行后侧边栏获得焦点，↑ ↓ 才能换位置。
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ManagementAreaPicker(selection: $model.area)
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 6)
                .accessibilityIdentifier("management.area")

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        switch model.area {
                        case .content: contentRows
                        case .settings: settingsRows
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .onChange(of: model.section) { _, section in
                    guard let section else { return }
                    proxy.scrollTo(section)
                }
            }
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onMoveCommand(perform: move)
    }

    // MARK: - 设置

    @ViewBuilder private var settingsRows: some View {
        ForEach(SettingsPage.Group.allCases, id: \.self) { group in
            SidebarHeader(title: Text(group.title))
            ForEach(group.pages, id: \.self) { page in
                row(.settings(page), title: Text(page.title)) {
                    Image(systemName: page.systemImage)
                }
            }
        }
    }

    // MARK: - 内容管理：库、集合、分类和剪贴板历史

    @ViewBuilder private var contentRows: some View {
        SidebarHeader(title: Text("Library"))
        row(.library, title: Text("All Items"), badge: nonZero(model.sidebarCounts.library)) {
            Image(systemName: "archivebox")
        }
        row(.recentlyDeleted, title: Text("Recently Deleted"), badge: nonZero(model.sidebarCounts.recentlyDeleted)) {
            Image(systemName: "trash")
        }

        SidebarHeader(title: Text("Collections")) {
            Button {
                Task { await model.createCollection() }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .hoverHighlight(in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(Text("New Collection"))
            .accessibilityLabel(Text("New Collection"))
        }
        ForEach(model.collections.summaries) { summary in
            row(.collection(summary.id), title: Text(verbatim: summary.collection.name), badge: summary.itemCount) {
                // D-87：和库中卡片的色块对应
                Image(systemName: "folder.fill")
                    .foregroundStyle(summary.collection.color.color)
            }
            .contextMenu {
                // D-73：菜单项不加结尾省略号
                Button("Edit Collection") { Task { await model.actions.edit(summary.collection) } }
                Button("Delete Collection", role: .destructive) {
                    Task { await model.actions.delete(summary.collection) }
                }
            }
        }
        if model.collections.summaries.isEmpty {
            Text("No Collections")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 8)
                .frame(height: SidebarRow<EmptyView>.height)
        }

        if !model.categories.isEmpty {
            SidebarHeader(title: Text("Categories")) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { isCategoriesExpanded.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(isCategoriesExpanded ? 90 : 0))
                        .frame(width: 20, height: 20)
                        .hoverHighlight(in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("Categories"))
                .accessibilityValue(Text(isCategoriesExpanded ? "Expanded" : "Collapsed"))
            }
            if isCategoriesExpanded {
                ForEach(model.categories, id: \.value) { option in
                    row(
                        .category(option.value), title: Text(CategoryName.title(for: option.value)),
                        badge: option.count
                    ) {
                        Image(systemName: "tag")
                    }
                }
            }
        }

        SidebarHeader(title: Text("Clipboard"))
        row(.clipboard, title: Text("Clipboard History"), badge: nonZero(model.sidebarCounts.clipboard)) {
            Image(systemName: "clock.arrow.circlepath")
        }
    }

    private func nonZero(_ count: Int) -> Int? {
        count > 0 ? count : nil
    }

    // MARK: - 导航

    private func row<Icon: View>(
        _ section: ManagementModel.Section, title: Text, badge: Int? = nil, @ViewBuilder icon: () -> Icon
    ) -> some View {
        SidebarRow(title: title, badge: badge, isSelected: model.section == section, icon: icon) {
            model.section = section
            isFocused = true
        }
        .id(section)
    }

    /// 当前区域中从上到下的位置，收起的分类不算。
    private var sections: [ManagementModel.Section] {
        switch model.area {
        case .settings:
            SettingsPage.Group.allCases.flatMap(\.pages).map { .settings($0) }
        case .content:
            [.library, .recentlyDeleted]
                + model.collections.summaries.map { .collection($0.id) }
                + (isCategoriesExpanded ? model.categories.map { .category($0.value) } : [])
                + [.clipboard]
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        let sections = sections
        guard let current = model.section, let index = sections.firstIndex(of: current) else { return }
        switch direction {
        case .up where index > 0: model.section = sections[index - 1]
        case .down where index < sections.count - 1: model.section = sections[index + 1]
        default: break
        }
    }
}

/// 分组标题，右侧可以放一个小按钮（新建集合、收起分类）。
private struct SidebarHeader<Accessory: View>: View {
    let title: Text
    private let accessory: Accessory

    init(title: Text, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 4) {
            title
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            accessory
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 22)
        .padding(.top, 12)
    }
}

/// 一行导航：强调色的单色符号（集合用自己的颜色，D-87）、名称和条目数。
private struct SidebarRow<Icon: View>: View {
    static var height: CGFloat { 30 }

    let title: Text
    let badge: Int?
    let isSelected: Bool
    private let icon: Icon
    private let action: () -> Void
    @State private var isHovering = false

    init(
        title: Text, badge: Int?, isSelected: Bool, @ViewBuilder icon: () -> Icon, action: @escaping () -> Void
    ) {
        self.title = title
        self.badge = badge
        self.isSelected = isSelected
        self.icon = icon()
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20, height: 20)
                title
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge, format: .number)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: Self.height)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.16) }
        return isHovering ? Color.controlHover : .clear
    }
}
