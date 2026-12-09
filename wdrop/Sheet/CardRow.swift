import AppKit
import Core
import SwiftUI

/// 卡片区（PRD-01 §3）：单行横向滚动，最近的在最左边。选中的卡片总在可见范围内。
struct CardRow: View {
    let cards: SheetCards
    /// 按住 ⌘ 时前 9 张卡片显示序号（D-25）。
    let isCommandHeld: Bool
    let tab: SheetModel.Tab
    let libraryView: SheetModel.LibraryView
    let collections: CollectionList
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if cards.expandedStack != nil {
                Button(action: cards.collapseStack) {
                    Image(systemName: "chevron.left")
                        .frame(width: 28, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("Back to Items"))
                .accessibilityLabel(Text("Back to Items"))
            }
            cardList
        }
        .environment(\.searchHighlight, cards.highlight)
    }

    private var cardList: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(Array(cards.displayedItems.enumerated()), id: \.element.id) { index, item in
                        ItemCard(
                            item: item, isSelected: cards.isSelected(item.id),
                            number: isCommandHeld && index < 9 ? index + 1 : nil,
                            selectionOrder: cards.selectionOrder(of: item.id), previews: cards.previews,
                            isTextTruncated: cards.isTextTruncated(for: item.id),
                            collection: collections.displayCollection(for: item, viewing: currentCollection)
                        )
                        .onTapGesture {
                            // PRD-01 §6.3：⌘ 点击、⇧ 点击多选
                            cards.click(item.id, modifiers: NSEvent.modifierFlags)
                        }
                        .contextMenu {
                            menu(for: item).labelStyle(.titleAndIcon)
                        }
                        // SH-24：悬停时才按需计算目标条目，避免每次重绘为所有卡片构建选区数组。
                        .modifier(
                            QuickActions(
                                targets: { targets(for: item) }, isRecentlyDeleted: isRecentlyDeleted,
                                perform: cards.perform
                            ) {
                                menu(for: item)
                            }
                        )
                        // SH-27：新条目从左侧滑入，删除时收缩消失
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.86).combined(with: .opacity))
                        .id(item.id)
                        // 拖出卡片时用来判断按下的是哪一张（PRD-01 §6.4）
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            cards.cardFrames[item.id] = frame
                        }
                        .onDisappear {
                            cards.cardFrames[item.id] = nil
                        }
                    }
                }
                // 卡片的阴影和选中框超出卡片本身，四周留出空间才不会被裁掉
                .padding(.horizontal, 8)
                .padding(.top, 12)
                .padding(.bottom, 16)
                // SH-27：只有增删卡片时才有动画；换位（CB-24 移到最前、再次复制）直接到新位置（D-68），所以比较集合而不是数组
                .animation(
                    reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.3),
                    value: cards.displayedIDSet)
            }
            .scrollIndicators(.never)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                cards.cardViewport = frame
            }
            .onDisappear { cards.cardViewport = nil }
            .padding(.horizontal, -8)
            .onChange(of: ScrollTarget(selection: cards.selection, resultsRevision: cards.resultsRevision)) {
                old, new in
                guard let selection = new.selection else { return }
                // SE-01：搜索和清空搜索立即定位；只有在同一批结果里移动选择时才平滑滚动。
                let animation: Animation? =
                    !reduceMotion && old.resultsRevision == new.resultsRevision ? .easeOut(duration: 0.2) : nil
                withAnimation(animation) {
                    proxy.scrollTo(selection)
                }
            }
        }
    }

    private struct ScrollTarget: Equatable {
        var selection: Item.ID?
        var resultsRevision: Int
    }

    private var isRecentlyDeleted: Bool {
        tab == .library && libraryView == .recentlyDeleted
    }

    /// 在多选的卡片上操作时，作用于全部选中的卡片（PRD-01 §6.3）。
    private func targets(for item: Item) -> [Item] {
        cards.isMultipleSelection && cards.isSelected(item.id) ? cards.selectedItems : [item]
    }

    /// 右键菜单（SH-25），也是快捷按钮中的「更多」（SH-24）。
    @ViewBuilder private func menu(for item: Item) -> some View {
        if cards.isMultipleSelection, cards.isSelected(item.id) {
            MultipleCardMenu(
                items: cards.selectedItems, isRecentlyDeleted: isRecentlyDeleted,
                collections: collections.collections, currentCollection: currentCollection
            ) {
                cards.perform($0)
            }
        } else {
            CardMenu(
                item: item, isRecentlyDeleted: isRecentlyDeleted,
                collections: collections.collections, currentCollection: currentCollection
            ) {
                cards.perform($0)
            }
        }
    }

    /// ST-24：正在看的集合。
    private var currentCollection: ItemCollection? {
        guard tab == .library, case .collection(let id) = libraryView else { return nil }
        return collections.collection(id: id)
    }
}

/// SH-24：鼠标悬停时在预览区右上角显示快捷按钮：钉住到库、更多（在「最近删除」中为恢复、更多）。
/// PRD-01 §8：按钮从小到大弹出；开启「减弱动态效果」时淡入。
private struct QuickActions<Menu: View>: ViewModifier {
    /// 按钮的底色。不用 Material：Sheet 中一出现 Material，底层的玻璃就会变样（更透、颜色更花），按钮消失后又恢复。
    private static var fill: Color {
        Color(light: NSColor(white: 0.97, alpha: 0.94), dark: NSColor(white: 0.24, alpha: 0.94))
    }

    let targets: () -> [Item]
    let isRecentlyDeleted: Bool
    let perform: (ItemCommand) -> Void
    @ViewBuilder let menu: () -> Menu
    @State private var isHovering = false
    @State private var hideTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 鼠标在卡片或按钮上。按钮出现后会遮住卡片，卡片的悬停状态可能短暂地掉一下再恢复，
    /// 如果每次都立刻隐藏按钮，按钮就会反复弹出和消失；所以隐藏稍微延后，期间重新悬停则取消。
    private func setHovering(_ hovering: Bool) {
        hideTask?.cancel()
        if hovering {
            isHovering = true
        } else {
            hideTask = Task {
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled { isHovering = false }
            }
        }
    }

    func body(content: Content) -> some View {
        content
            .onHover(perform: setHovering)
            .overlay(alignment: .topTrailing) {
                if isHovering {
                    buttons(for: targets())
                        .onHover(perform: setHovering)
                        // 放在卡片头部下面，不挡住来源 App 和时间
                        .padding(.top, ItemCard.headerHeight + 6)
                        .padding(.trailing, 6)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.22, bounce: 0.35), value: isHovering)
    }

    /// U-03：单张失效引用文件直接提供一步「重新定位」，不再深埋三级菜单。
    private func missingReferenceItem(in items: [Item]) -> Item? {
        guard !isRecentlyDeleted, items.count == 1, let first = items.first,
            first.storage == .reference, first.health == .missing, !first.isStack
        else { return nil }
        return first
    }

    private func buttons(for items: [Item]) -> some View {
        HStack(spacing: 2) {
            if isRecentlyDeleted {
                button("Restore", systemImage: "arrow.uturn.backward") { perform(.restore(items)) }
            } else if let missing = missingReferenceItem(in: items) {
                Button {
                    perform(.relocate(missing))
                } label: {
                    Label("Relocate", systemImage: "folder.badge.questionmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Color.red, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(Text("Relocate"))
            } else {
                if items.contains(where: { $0.zone != .library }) {
                    button("Pin to Library", systemImage: "pin") { perform(.pin(items)) }
                }
            }
            SwiftUI.Menu {
                menu().labelStyle(.titleAndIcon)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .hoverHighlight(in: Circle())
            .help(Text("More"))
            .accessibilityLabel(Text("More"))
        }
        .font(.system(size: 11.5, weight: .semibold))
        .padding(2)
        .background(Self.fill, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
    }

    private func button(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(in: Circle())
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }
}

/// 多选时的右键菜单（PRD-01 §6.3）：一起粘贴、复制、钉住、删除。
private struct MultipleCardMenu: View {
    let items: [Item]
    let isRecentlyDeleted: Bool
    let collections: [ItemCollection]
    let currentCollection: ItemCollection?
    let perform: (ItemCommand) -> Void

    var body: some View {
        if isRecentlyDeleted {
            Button("Restore \(items.count) Items") { perform(.restore(items)) }
            Divider()
            Button("Delete \(items.count) Items Permanently", systemImage: "trash", role: .destructive) {
                perform(.delete(items))
            }
        } else {
            Button("Paste \(items.count) Items") { perform(.paste(items, plainText: false)) }
            Button("Copy \(items.count) Items") { perform(.copy(items)) }
            if items.allSatisfy({ $0.storage == .reference }) {
                Button("Copy \(items.count) Paths") { perform(.copyPath(items)) }
            }
            Divider()
            if items.contains(where: { $0.zone != .library }) {
                Button("Pin \(items.count) Items to Library", systemImage: "pin") { perform(.pin(items)) }
            }
            // ST-24：集合按整堆管理，子卡片不提供会被数据库忽略的成员入口。
            if items.allSatisfy({ $0.parentRowID == nil }) {
                CollectionMenu(items: items, collections: collections, current: currentCollection, perform: perform)
            }
            Button(
                items.first?.zone == .library
                    ? "Move \(items.count) Items to Recently Deleted" : "Delete \(items.count) Items",
                systemImage: "trash", role: .destructive
            ) {
                perform(.delete(items))
            }
        }
    }
}

/// 卡片的右键菜单（SH-25）：按条目的类型和状态显示可用的项。
private struct CardMenu: View {
    let item: Item
    let isRecentlyDeleted: Bool
    let collections: [ItemCollection]
    let currentCollection: ItemCollection?
    let perform: (ItemCommand) -> Void

    var body: some View {
        if isRecentlyDeleted {
            Button("Restore") { perform(.restore([item])) }
            Button("View Item") { perform(.quickLook(item)) }
            Divider()
            Button("Delete Permanently", systemImage: "trash", role: .destructive) { perform(.delete([item])) }
        } else {
            Button("Paste") { perform(.paste([item], plainText: false)) }
            if item.kind == .richText {
                Button("Paste as Plain Text") { perform(.paste([item], plainText: true)) }
            }
            Button("Copy") { perform(.copy([item])) }
            Button("View Item") { perform(.quickLook(item)) }
            if item.isFile || item.kind == .link {
                Divider()
                Button("Open") { perform(.open(item)) }
            }
            if item.storage == .reference {
                Button("Show in Finder") { perform(.revealInFinder(item)) }
                // ST-35、D-42：只有引用的文件在用户自己的文件夹中
                Button("Copy Path") { perform(.copyPath([item])) }
            }
            Divider()
            if item.zone != .library {
                Button("Pin to Library", systemImage: "pin") { perform(.pin([item])) }
            }
            if item.parentRowID == nil {
                CollectionMenu(items: [item], collections: collections, current: currentCollection, perform: perform)
            }
            // ST-26
            if item.isContentEditable {
                Button("Edit") { perform(.edit(item)) }
            }
            // ST-25
            Button("Rename") { perform(.rename(item)) }
            if item.isFile {
                StorageMenu(item: item, perform: perform)
            }
            CategoryMenu(items: [item], perform: perform)
            if [.text, .richText, .link].contains(item.kind) {
                TransformMenu(item: item, perform: perform)
            }
            // D-36：识别可能有误，可以手动改
            if !item.isFile {
                Button(item.isSensitive ? "Not Sensitive" : "Mark as Sensitive") {
                    perform(.setSensitive(item, !item.isSensitive))
                }
            }
            Button(
                item.zone == .library ? "Move to Recently Deleted" : "Delete", systemImage: "trash", role: .destructive
            ) {
                perform(.delete([item]))
            }
        }
    }
}

/// 文本变换 ▸（CB-26、PRD-01 §6.2）：变换后粘贴，不改动原条目。
private struct TransformMenu: View {
    let item: Item
    let perform: (ItemCommand) -> Void

    var body: some View {
        Menu("Transform Text") {
            ForEach(Self.groups, id: \.self) { group in
                Section {
                    ForEach(group, id: \.self) { transform in
                        Button(transform.title) { perform(.transformText(item, transform)) }
                    }
                }
            }
        }
    }

    private static let groups: [[TextTransform]] = [
        [.trimWhitespace],
        [.uppercase, .lowercase],
        [.formatJSON, .minifyJSON],
        [.base64Encode, .base64Decode, .urlEncode, .urlDecode],
        [.timestamp],
    ]
}

extension TextTransform {
    var title: LocalizedStringKey {
        switch self {
        case .trimWhitespace: "Trim Whitespace"
        case .uppercase: "UPPERCASE"
        case .lowercase: "lowercase"
        case .formatJSON: "Format JSON"
        case .minifyJSON: "Minify JSON"
        case .base64Encode: "Base64 Encode"
        case .base64Decode: "Base64 Decode"
        case .urlEncode: "URL Encode"
        case .urlDecode: "URL Decode"
        case .timestamp: "Timestamp ↔ Date"
        }
    }

    /// 文字不符合要求时的提示。
    var failureMessage: LocalizedStringKey {
        switch self {
        case .formatJSON, .minifyJSON: "This text isn't valid JSON"
        case .base64Decode: "This text isn't valid Base64"
        case .urlDecode: "This text isn't valid URL encoding"
        case .timestamp: "This text isn't a timestamp or a date"
        default: "This text can't be transformed"
        }
    }
}

/// 存储方式 ▸（PRD-02 §8）：只显示当前状态可用的项。
private struct StorageMenu: View {
    let item: Item
    let perform: (ItemCommand) -> Void

    var body: some View {
        Menu("Storage") {
            Section(currentTitle) {
                switch item.storage {
                case .reference:
                    if item.health == .missing && !item.isStack {
                        Button("Relocate") { perform(.relocate(item)) }
                    } else {
                        Button("Convert to Copy") { perform(.convertToCopy(item)) }
                        Button("Move into Library") { perform(.moveIntoLibrary(item)) }
                    }
                case .copy:
                    Button("Export To") { perform(.export(item)) }
                case .moved:
                    Button("Put Back") { perform(.putBack(item)) }
                    Button("Export To") { perform(.export(item)) }
                }
            }
        }
    }

    private var currentTitle: LocalizedStringKey {
        switch item.storage {
        case .reference: "Current: Reference, location only"
        case .copy: "Current: Copy, a separate copy"
        case .moved: "Current: Moved into wdrop"
        }
    }
}
