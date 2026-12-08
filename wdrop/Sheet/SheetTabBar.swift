import AppKit
import Core
import SwiftUI

/// 区域标签：剪贴板 / 暂存 / 库 ▾，位于顶部栏正中间（PRD-01 §3、D-25）。
///
/// 选中标签的底色是一块胶囊，切换时滑到新标签下面（PRD-01 §8）；开启「减弱动态效果」时改为淡入淡出。
/// 暂存的数量随暂存功能（M2）加入。
struct SheetTabBar: View {
    private static let height: CGFloat = 30
    private static let inset: CGFloat = 2
    private static let animation = Animation.spring(duration: 0.36, bounce: 0.25)

    let model: SheetModel
    /// ST-24：下拉菜单中的集合。
    let collections: CollectionList
    /// ST-24、ST-27：下拉菜单中的新建和修改。
    let perform: (ItemCommand) -> Void
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            segment(.clipboard) {
                tabButton(Text("Clipboard"), for: .clipboard)
            }
            segment(.shelf) {
                tabButton(Text("Shelf"), for: .shelf)
            }
            segment(.library) {
                HStack(spacing: 0) {
                    tabButton(libraryTitle, for: .library, minWidth: 44, trailingPadding: 4)
                    libraryMenu
                }
            }
        }
        .padding(Self.inset)
        .frame(height: Self.height)
        .background(Capsule().fill(Color.segmentTrack))
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Self.animation, value: model.tab)
        // 库标签的文字变成「最近删除」时，胶囊跟着变宽
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Self.animation, value: model.libraryView)
    }

    private var libraryTitle: Text {
        switch model.libraryView {
        case .all: Text("Library")
        case .recentlyDeleted: Text("Recently Deleted")
        case .collection(let id): Text(verbatim: collections.collection(id: id)?.name ?? "")
        }
    }

    private func segment(_ tab: SheetModel.Tab, @ViewBuilder content: () -> some View) -> some View {
        Segment(isSelected: model.tab == tab, namespace: namespace, content: content())
    }

    private func tabButton(
        _ title: Text, for tab: SheetModel.Tab, minWidth: CGFloat = 68, trailingPadding: CGFloat = 16
    ) -> some View {
        let isSelected = model.tab == tab
        return Button {
            // 点击已选中的「库」标签时保留当前视图；点击其他标签时回到「全部」（见 SheetModel.select）
            model.select(tab)
        } label: {
            // 贴合文字自然宽度，仅在集合名称超过上限时截断，避免空拉到 160pt 撑宽整条标签栏。
            CappedWidth(maxWidth: 160) {
                title
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.leading, 16)
            .padding(.trailing, trailingPadding)
            .frame(minWidth: minWidth, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// 正在看的集合（ST-24）。
    private var currentCollection: ItemCollection? {
        guard model.tab == .library, case .collection(let id) = model.libraryView else { return nil }
        return collections.collection(id: id)
    }

    /// 「库」标签的下拉菜单：全部 / 各集合（ST-24）/ 新建 / 最近删除（MW-02）。
    private var libraryMenu: some View {
        Menu {
            Toggle("All", isOn: libraryViewBinding(.all))
            if !collections.summaries.isEmpty {
                Section("Collections") {
                    ForEach(collections.summaries) { summary in
                        Toggle(isOn: libraryViewBinding(.collection(summary.id))) {
                            Label {
                                Text(verbatim: summary.collection.name)
                            } icon: {
                                Image(nsImage: summary.collection.color.menuImage)
                            }
                            .labelStyle(.titleAndIcon)
                        }
                        .badge(summary.itemCount)
                    }
                }
            }
            Divider()
            Button("New Collection") { perform(.newCollection) }
            // ST-27：正在看某个集合时，新建的文字加入这个集合
            Button("New Text") { perform(.newText(currentCollection)) }
            if let collection = currentCollection {
                Button("Edit “\(collection.name)”") { perform(.editCollection(collection)) }
                Button("Delete “\(collection.name)”", role: .destructive) {
                    perform(.deleteCollection(collection))
                }
            }
            Divider()
            Toggle("Recently Deleted", isOn: libraryViewBinding(.recentlyDeleted))
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .hoverHighlight(in: Circle())
        .padding(.trailing, 2)
        .accessibilityLabel(Text("Library View"))
    }

    private func libraryViewBinding(_ view: SheetModel.LibraryView) -> Binding<Bool> {
        Binding {
            model.tab == .library && model.libraryView == view
        } set: { _ in
            model.showLibrary(view)
        }
    }
}

/// 一个标签的底色：悬停时浅灰，选中时是白色胶囊（深色模式为半透明白）。
private struct Segment<Content: View>: View {
    let isSelected: Bool
    let namespace: Namespace.ID
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .frame(height: SegmentStyle.height)
            .hoverHighlight(in: Capsule(), isEnabled: !isSelected)
            .background {
                if isSelected {
                    pill
                }
            }
    }

    @ViewBuilder private var pill: some View {
        let shape = Capsule()
            .fill(Color.segmentSelected)
            .shadow(color: .black.opacity(0.1), radius: 1, y: 1)
        if reduceMotion {
            shape
        } else {
            // 所有标签共用同一个 id，选中的标签变化时胶囊从旧位置滑到新位置
            shape.matchedGeometryEffect(id: "selection", in: namespace)
        }
    }
}

/// 泛型类型中不能有静态存储属性，所以 `Segment` 的常量放在这里。
private enum SegmentStyle {
    static let height: CGFloat = 26
}

/// 贴合子视图自然宽度，仅在超过上限时向下限制提议宽度以触发省略截断。
private struct CappedWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        return subview.sizeThatFits(ProposedViewSize(width: limit, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
