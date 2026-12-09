import AppKit
import Core
import GRDB
import OSLog
import Observation
import Search
import Storage
import SwiftUI

/// 卡片区的数据：当前标签和搜索词下的条目，以及选中的卡片（PRD-01 §3、§6.1）。
///
/// 数据库是唯一的数据来源：通过观察数据库得到条目，数据库变化时自动更新。
@Observable
final class SheetCards {
    /// 一次最多显示的卡片数。更早的条目用搜索找到；滚动时继续加载随性能优化（M4）加入。
    static let limit = 500

    /// 卡片区显示哪些条目。
    struct Filter: Equatable {
        var tab: SheetModel.Tab
        var libraryView: SheetModel.LibraryView
        var query: String
        var filters = FilterSelection()
    }

    /// SE-03、SH-11：筛选菜单中的选择。每一项单选，nil 表示不限；切换标签时清除。
    struct FilterSelection: Equatable {
        var kind: ItemKind?
        var storage: StorageMode?
        var sourceApp: String?
        var category: String?
        var time: TimeRange?

        var isEmpty: Bool { self == FilterSelection() }

        /// 「今天」从当天 0 点算起，按选择时的时间计算。
        func itemFilter(now: Date = .now) -> ItemFilter {
            ItemFilter(
                kind: kind, storage: storage, sourceApp: sourceApp, category: category, since: time?.since(now))
        }
    }

    /// SE-03：时间筛选。
    enum TimeRange: CaseIterable {
        case today, week, month

        func since(_ now: Date) -> Date {
            switch self {
            case .today: Calendar.current.startOfDay(for: now)
            case .week: now.addingTimeInterval(-7 * 86_400)
            case .month: now.addingTimeInterval(-30 * 86_400)
            }
        }

        var title: LocalizedStringResource {
            switch self {
            case .today: "Today"
            case .week: "Last 7 Days"
            case .month: "Last 30 Days"
            }
        }
    }

    private(set) var items: [Item] = [] {
        didSet { rebuildDisplayedIndex() }
    }
    private var truncatedTextIDs: Set<Item.ID> = []
    /// SH-11：闲置释放后停止观察，重新打开时从数据库加载。
    private(set) var isSuspended = false
    private(set) var hasLoaded = false
    private(set) var contentGeneration = 0
    /// SE-01：每次切换搜索或筛选的首批结果，用于立即定位首项，避免同时播放长距离滚动动画。
    private(set) var resultsRevision = 0
    @ObservationIgnored private var displayedScope: ItemSearch.Scope?
    /// SE-06：当前结果的卡片上高亮的搜索词，和结果一起更新。
    private(set) var highlight: SearchHighlight?
    /// SH-20、ST-13：点击堆后显示其子卡片，返回后仍保留整堆的选择和拖出入口。
    private(set) var expandedStack: Item? {
        didSet { rebuildDisplayedIndex() }
    }
    private(set) var stackFiles: [Item] = [] {
        didSet { rebuildDisplayedIndex() }
    }
    @ObservationIgnored private var stackObservation: Task<Void, Never>?
    var displayedItems: [Item] { expandedStack == nil ? items : stackFiles }
    /// 缓存当前展示项的 ID 集合和 O(1) 查找索引，避免每次重绘和按键都线性扫描或重建字典。
    private(set) var displayedIDSet: Set<Item.ID> = []
    @ObservationIgnored private var displayedByID: [Item.ID: Item] = [:]
    @ObservationIgnored private var displayedIndexByID: [Item.ID: Int] = [:]
    /// SH-26：卡片尺寸，每次弹出 Sheet 时按设置更新。
    var cardSize = CardSize.medium
    /// 筛选菜单的选择，由筛选按钮修改。
    var filterSelection = FilterSelection()
    /// 筛选菜单中列出的选项（SE-03）。
    private(set) var facets = ItemFacets()
    /// 当前的卡片：有卡片时总有一张，← / → 从它开始移动，空格预览它。多选时是最后选中的一张。
    private(set) var selection: Item.ID?
    /// 选中的全部卡片，按选择的顺序排列，包括当前的卡片（PRD-01 §6.3）。↩ 粘贴的就是它们。
    private(set) var selectedIDs: [Item.ID] = [] {
        didSet { rebuildSelectionIndex() }
    }
    @ObservationIgnored private var selectedIDSet: Set<Item.ID> = []
    @ObservationIgnored private var selectionOrderByID: [Item.ID: Int] = [:]
    /// ⇧ 扩展多选的起点（PRD-01 §6.3）：最近一次单击或 ⌘ 点击的卡片。
    @ObservationIgnored private var anchor: Item.ID?
    /// 设定起点时已经选中的其他卡片，⇧ 扩展时保留。
    @ObservationIgnored private var anchorBase: [Item.ID] = []

    @ObservationIgnored let library: Library
    @ObservationIgnored let previews: PreviewLoader
    /// 由 `SheetController` 设置，执行对卡片的操作。
    @ObservationIgnored var perform: (ItemCommand) -> Void = { _ in }
    /// 卡片在窗口中的位置（左上角为原点），拖出卡片时用来判断按下的是哪一张（PRD-01 §6.4）。
    @ObservationIgnored var cardFrames: [Item.ID: CGRect] = [:]
    /// ST-13：滚动容器的可见区域，屏幕外的卡片不能覆盖返回按钮等相邻控件。
    @ObservationIgnored var cardViewport: CGRect?
    @ObservationIgnored private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Sheet")

    init(library: Library) {
        self.library = library
        previews = PreviewLoader(library: library)
    }

    private var database: AppDatabase { library.database }

    /// SH-11：只释放可以重新读取的内容，保留筛选和卡片尺寸。
    func suspend() {
        contentGeneration &+= 1
        isSuspended = true
        hasLoaded = false
        stackObservation?.cancel()
        stackObservation = nil
        expandedStack = nil
        stackFiles = []
        items = []
        truncatedTextIDs = []
        facets = ItemFacets()
        highlight = nil
        displayedScope = nil
        selection = nil
        selectedIDs = []
        anchor = nil
        anchorBase = []
        cardFrames = [:]
        cardViewport = nil
        TextPreviewContent.clearCache()
    }

    func resume() {
        isSuspended = false
    }

    func isTextTruncated(for id: Item.ID) -> Bool {
        truncatedTextIDs.contains(id)
    }

    private func rebuildDisplayedIndex() {
        let current = displayedItems
        var byID: [Item.ID: Item] = Dictionary(minimumCapacity: current.count)
        var indexByID: [Item.ID: Int] = Dictionary(minimumCapacity: current.count)
        var idSet = Set<Item.ID>(minimumCapacity: current.count)
        for (index, item) in current.enumerated() {
            if byID[item.id] == nil {
                byID[item.id] = item
                indexByID[item.id] = index
            }
            idSet.insert(item.id)
        }
        displayedByID = byID
        displayedIndexByID = indexByID
        if displayedIDSet != idSet {
            displayedIDSet = idSet
        }
    }

    private func rebuildSelectionIndex() {
        selectedIDSet = Set(selectedIDs)
        if selectedIDs.count > 1 {
            var order: [Item.ID: Int] = Dictionary(minimumCapacity: selectedIDs.count)
            for (index, id) in selectedIDs.enumerated() {
                order[id] = index + 1
            }
            selectionOrderByID = order
        } else if !selectionOrderByID.isEmpty {
            selectionOrderByID = [:]
        }
    }

    var selectedItem: Item? {
        _ = displayedItems
        return selection.flatMap { displayedByID[$0] }
    }

    /// 选中的条目，按选择的顺序（CB-25）。
    var selectedItems: [Item] {
        _ = displayedItems
        return selectedIDs.compactMap { displayedByID[$0] }
    }

    func isSelected(_ id: Item.ID) -> Bool {
        _ = selectedIDs
        return selectedIDSet.contains(id)
    }

    /// PRD-01 §6.3：选中了不止一张卡片。
    var isMultipleSelection: Bool { selectedIDs.count > 1 }

    /// U-02、PRD-01 §6.3：多选时按实际粘贴顺序编号，从 1 开始。
    func selectionOrder(of id: Item.ID) -> Int? {
        _ = selectedIDs
        return selectionOrderByID[id]
    }

    func clearMultipleSelection() {
        if let selection {
            select(selection)
        } else {
            selectFirst()
        }
    }

    /// 持续观察筛选条件下的条目，直到任务被取消（筛选条件变化时由视图重新开始）。
    func observe(_ filter: Filter) async {
        guard !Task.isCancelled, !isSuspended else { return }
        let generation = contentGeneration
        let search = Self.search(for: filter)
        // SE-01：等待新结果时不能取用旧选择，也不必播放旧卡片的取消选择动画。
        var transaction = Transaction()
        transaction.disablesAnimations = displayedScope == nil || displayedScope == search.scope
        withTransaction(transaction) {
            collapseStack()
            selection = nil
            selectedIDs = []
        }
        do {
            try await consume(database.observeCardRows(search), search: search, generation: generation)
        } catch is CancellationError {
        } catch {
            logger.error("observe items failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 持续统计筛选菜单的选项（SE-03），和条目的观察分开进行，在后台读取，不影响搜索结果出现的速度（SE-01）。
    func observeFacets(_ filter: Filter) async {
        guard !Task.isCancelled, !isSuspended else { return }
        let generation = contentGeneration
        do {
            for try await facets in database.observeFacets(Self.search(for: filter)) {
                try Task.checkCancellation()
                guard !isSuspended, generation == contentGeneration else { return }
                self.facets = facets
            }
        } catch is CancellationError {
        } catch {
            logger.error("observe facets failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func search(for filter: Filter) -> ItemSearch {
        let scope: ItemSearch.Scope =
            switch (filter.tab, filter.libraryView) {
            case (.clipboard, _): .zone(.clipboard)
            case (.shelf, _): .zone(.shelf)
            case (.library, .all): .zone(.library)
            case (.library, .recentlyDeleted): .recentlyDeleted
            case (.library, .collection(let id)): .collection(id)
            }
        let itemFilter = filter.filters.itemFilter()
        // ST-23：浏览「最近删除」时按删除时间，搜索和筛选沿用搜索结果的顺序。
        let sort: ItemSearch.Sort? =
            scope == .recentlyDeleted && filter.query.allSatisfy(\.isWhitespace) && itemFilter.isEmpty
            ? .init(.date, ascending: false) : nil
        // SE-02：搜索分类名（中英文）也能找到条目
        return ItemSearch(
            query: filter.query, in: scope, filter: itemFilter, sort: sort, limit: Self.limit,
            categoryKeys: CategoryName.keys(matching:))
    }

    private func consume(
        _ updates: AsyncValueObservation<[ItemRow]>, search: ItemSearch, generation: Int
    ) async throws {
        var isInitialResult = true
        for try await rows in updates {
            try Task.checkCancellation()
            guard !isSuspended, generation == contentGeneration else { return }
            let items = rows.map(\.item)
            // SE-01：搜索替换结果不是增删条目。一次提交结果、高亮和选择，避免整排卡片
            // 播放退出 / 进入动画；区域切换和后续真实增删仍保留 PRD-01 §8、SH-27 的动效。
            var transaction = Transaction()
            transaction.disablesAnimations =
                isInitialResult && (displayedScope == nil || displayedScope == search.scope)
            withTransaction(transaction) {
                self.items = items
                self.truncatedTextIDs = Set(rows.lazy.filter(\.isTextTruncated).map(\.id))
                self.hasLoaded = true
                self.highlight = search.highlight
                if let expandedStack {
                    if let current = items.first(where: { $0.id == expandedStack.id }), current.deletedAt == nil {
                        self.expandedStack = current
                    } else {
                        collapseStack()
                    }
                }
                if isInitialResult {
                    displayedScope = search.scope
                    resultsRevision &+= 1
                    selectFirst()
                } else {
                    reconcileSelection()
                }
            }
            isInitialResult = false
        }
    }

    /// PRD-01 §11：新条目到来时保持选择；删除后只移除失效的选择。
    private func reconcileSelection() {
        let ids = displayedIDSet
        if selectedIDs.contains(where: { !ids.contains($0) }) {
            selectedIDs.removeAll { !ids.contains($0) }
        }
        if let selection, !ids.contains(selection) { self.selection = selectedIDs.last }
        if selection == nil { selectFirst() }
    }

    func expandStack(_ stack: Item) {
        guard !isSuspended, stack.isStack, stack.deletedAt == nil else { return }
        do {
            let files = try database.files(in: stack)
            guard !files.isEmpty else { return }
            stackObservation?.cancel()
            expandedStack = stack
            stackFiles = files
            cardFrames = [:]
            selectFirst()
            let database = database
            stackObservation = Task { [weak self] in
                do {
                    for try await files in database.observeFiles(in: stack) {
                        guard !Task.isCancelled, let self, self.expandedStack?.id == stack.id else { return }
                        self.stackFiles = files
                        if files.isEmpty { self.collapseStack() }
                        self.reconcileSelection()
                    }
                } catch is CancellationError {
                } catch {
                    self?.logger.error("observe stack failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            logger.error("expand stack failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func collapseStack() {
        guard let stack = expandedStack else { return }
        stackObservation?.cancel()
        stackObservation = nil
        expandedStack = nil
        stackFiles = []
        cardFrames = [:]
        if items.contains(where: { $0.id == stack.id }) {
            select(stack.id)
        } else {
            selectFirst()
        }
    }

    /// 只选中这一张卡片，并以它作为 ⇧ 扩展的起点。
    func select(_ id: Item.ID) {
        selection = id
        selectedIDs = [id]
        anchor = id
        anchorBase = []
    }

    /// 点击卡片（PRD-01 §6.3）：⌘ 点击加入或移出多选，⇧ 点击从起点选到这一张，否则只选中这一张。
    func click(_ id: Item.ID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            toggleSelection(id)
        } else if modifiers.contains(.shift) {
            extendSelection(to: id)
        } else if expandedStack == nil, let item = displayedByID[id], item.isStack,
            item.deletedAt == nil
        {
            expandStack(item)
        } else {
            select(id)
        }
    }

    /// ⌘ 点击：没选中时加到最后，已选中时移出（至少保留一张）。这一张成为新的起点。
    func toggleSelection(_ id: Item.ID) {
        if let index = selectedIDs.firstIndex(of: id) {
            guard selectedIDs.count > 1 else { return }
            selectedIDs.remove(at: index)
            selection = selectedIDs.last
        } else {
            selectedIDs.append(id)
            selection = id
        }
        anchor = id
        anchorBase = selectedIDs.filter { $0 != id }
    }

    /// ⇧ 点击、⇧← / ⇧→：选中从起点到这一张之间的卡片，按从起点出发的顺序排在之前选中的卡片后面。
    func extendSelection(to id: Item.ID) {
        let items = displayedItems
        guard let anchor, let start = displayedIndexByID[anchor],
            let end = displayedIndexByID[id]
        else {
            select(id)
            return
        }
        let range = stride(from: start, through: end, by: start <= end ? 1 : -1).map { items[$0].id }
        let rangeSet = Set(range)
        selectedIDs = anchorBase.filter { !rangeSet.contains($0) } + range
        selection = id
    }

    /// 弹出 Sheet 时选中最新的一张。
    func selectFirst() {
        if let first = displayedItems.first?.id {
            select(first)
        } else {
            selection = nil
            selectedIDs = []
        }
    }

    /// ← / →：选择上一张 / 下一张，到头后停住。`extending` 为 true 时（⇧← / ⇧→）扩展多选。
    func moveSelection(by offset: Int, extending: Bool = false) {
        let items = displayedItems
        guard let selection, let index = displayedIndexByID[selection] else {
            selectFirst()
            return
        }
        let id = items[(index + offset).clamped(to: 0...(items.count - 1))].id
        if extending {
            extendSelection(to: id)
        } else {
            select(id)
        }
    }

    /// 窗口中这个位置上的卡片。
    func item(at point: CGPoint) -> Item? {
        guard cardViewport?.contains(point) == true else { return nil }
        return displayedItems.first { cardFrames[$0.id]?.contains(point) == true }
    }

    /// ⌘1–⌘9：第几张卡片，从 0 开始。
    func item(at index: Int) -> Item? {
        displayedItems.indices.contains(index) ? displayedItems[index] : nil
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
