import AppKit
import Core
import GRDB
import OSLog
import Observation
import Search
import Storage

/// 管理窗口的状态（PRD-01 §9、MW-01）：侧边栏选中的位置、搜索词、视图、排序、选中的条目，以及当前显示的条目。
/// 内容管理和设置共用窗口，各有自己的侧边栏（D-61）。
@Observable
final class ManagementModel {
    /// 侧边栏中的位置（PRD-01 §9）。
    enum Section: Hashable {
        /// 库：全部。
        case library
        /// 库中的一个集合（ST-24）。
        case collection(ItemCollection.ID)
        /// 库中某个分类的条目（PRD-01 §9「按分类」）。
        case category(String)
        case recentlyDeleted
        /// 剪贴板的完整历史（MW-03、CB-35）。
        case clipboard
        /// 设置的一页（D-61），包括存储页面（MW-04、ST-53）。
        case settings(SettingsPage)

        var isSettings: Bool {
            if case .settings = self { true } else { false }
        }
    }

    /// 打开窗口时去哪里（D-63）：「管理与设置」回到上次看的位置，⌘, 打开上次看的设置页。
    enum Destination {
        case lastViewed, content, settings
        case settingsPage(SettingsPage)
    }

    /// U-08：记住当前引导的目标和来源，供目标设置页显示返回入口。
    struct SettingsRedirect: Equatable {
        let target: SettingsPage
        let origin: SettingsPage
        let message: LocalizedStringResource
    }

    /// 同一窗口中的两个区域（MW-01、D-61），各自回到上次看的位置。
    enum Area: CaseIterable, Hashable {
        case content, settings

        var title: LocalizedStringResource {
            switch self {
            case .content: "Manage"
            case .settings: "Settings"
            }
        }
    }

    /// 内容区的两种视图（MW-01）。
    enum Layout: String {
        case grid, list
    }

    /// 一次读取多少条，更多的点「显示更多」再读。
    static let pageSize = 1_000

    var section: Section? = .library {
        didSet {
            guard section != oldValue else { return }
            if let settingsRedirect, section != .settings(settingsRedirect.target) {
                self.settingsRedirect = nil
            }
            switch section {
            case .settings(let page): lastSettingsPage = page
            case let section?:
                // 去设置再回来时保留筛选、搜索词、选中项和已加载的页数。
                guard section != lastBrowserSection else { return }
                lastBrowserSection = section
                selection = []
                query = ""
                filterSelection = .init()
                hasLoaded = false
            case nil: break
            }
        }
    }

    var area: Area {
        get { section?.isSettings == true ? .settings : .content }
        set { open(newValue == .settings ? .settings : .content) }
    }
    var query = "" {
        didSet { limit = Self.pageSize }
    }
    var filterSelection = SheetCards.FilterSelection() {
        didSet {
            if filterSelection.time != oldValue.time { filterReferenceDate = .now }
            limit = Self.pageSize
        }
    }
    // U-06：同一次时间筛选使用相同的起算时间，避免重复读取 request 时改变观察任务的标识。
    @ObservationIgnored private var filterReferenceDate = Date.now
    private(set) var facets = ItemFacets()
    private(set) var sidebarCounts = SidebarCounts()
    private(set) var settingsRedirect: SettingsRedirect?
    /// 列表视图的列标题和网格视图的排序菜单共用；只用第一项，由数据库排序（MW-01）。
    var sortOrder: [KeyPathComparator<ItemRow>] = [KeyPathComparator(\.sortDate, order: .reverse)] {
        didSet { limit = Self.pageSize }
    }
    var selection: Set<Item.ID> = []
    private(set) var result = ItemRows() {
        didSet {
            rowByID = Dictionary(result.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    @ObservationIgnored private var rowByID: [Item.ID: ItemRow] = [:]
    /// SE-06：网格中当前结果的卡片上高亮的搜索词，和结果一起更新。
    private(set) var highlight: SearchHighlight?
    /// 换到侧边栏中的另一个位置后，第一次读到结果之前为 false：期间不显示「没有条目」。
    private(set) var hasLoaded = false
    /// 读取的条数上限。
    private(set) var limit = pageSize
    /// 库中有哪些分类，侧边栏「分类」中列出。
    private(set) var categories: [ItemFacets.Option<String>] = []
    /// 窗口打开时才观察数据库，关闭后不再读取。
    var isWindowOpen = false {
        didSet {
            guard isWindowOpen != oldValue else { return }
            contentGeneration &+= 1
            if isWindowOpen {
                filterReferenceDate = .now
                isContentReleased = false
            }
        }
    }
    /// SH-11：让网格/表格卸载自身持有的图片；设置页及其未保存的输入不受影响。
    private(set) var isContentReleased = false
    private(set) var contentGeneration = 0
    /// 上次浏览的位置和上次看的设置页，在两者之间切换时回到那里（D-61）。
    @ObservationIgnored private var lastBrowserSection: Section = .library
    @ObservationIgnored private var lastSettingsPage: SettingsPage = .general

    @ObservationIgnored let library: Library
    @ObservationIgnored let collections: CollectionList
    @ObservationIgnored let actions: ItemActions
    @ObservationIgnored let previews: PreviewLoader
    @ObservationIgnored var onQuickLook: (Item) -> Void = { _ in }
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Management")

    init(library: Library, collections: CollectionList, actions: ItemActions, previews: PreviewLoader) {
        self.library = library
        self.collections = collections
        self.actions = actions
        self.previews = previews
        libraryLayout = Layout(rawValue: defaults.string(forKey: Self.libraryLayoutKey) ?? "") ?? .grid
        clipboardLayout = Layout(rawValue: defaults.string(forKey: Self.clipboardLayoutKey) ?? "") ?? .list
        showsInspector = defaults.bool(forKey: Self.showsInspectorKey)
    }

    var database: AppDatabase { library.database }

    /// SH-11：释放结果和分类统计，保留位置、筛选、排序和布局；重开只加载第一页。
    func releaseIdleContent() {
        guard !isWindowOpen else { return }
        contentGeneration &+= 1
        isContentReleased = true
        result = ItemRows()
        categories = []
        facets = ItemFacets()
        highlight = nil
        hasLoaded = false
        selection = []
        anchor = nil
        limit = Self.pageSize
        TextPreviewContent.clearCache()
    }

    // MARK: - 视图

    private static let libraryLayoutKey = "management.libraryLayout"
    private static let clipboardLayoutKey = "management.clipboardLayout"
    private static let showsInspectorKey = "management.showsInspector"
    /// U-06：记住右侧预览抽屉的开关，新安装时默认收起。
    var showsInspector: Bool {
        didSet { defaults.set(showsInspector, forKey: Self.showsInspectorKey) }
    }

    /// 库默认用网格，剪贴板历史默认用列表（CB-35「表格」）；各自记住上次的选择。
    private var libraryLayout: Layout
    private var clipboardLayout: Layout

    var layout: Layout {
        get { section == .clipboard ? clipboardLayout : libraryLayout }
        set {
            if section == .clipboard {
                clipboardLayout = newValue
                defaults.set(newValue.rawValue, forKey: Self.clipboardLayoutKey)
            } else {
                libraryLayout = newValue
                defaults.set(newValue.rawValue, forKey: Self.libraryLayoutKey)
            }
        }
    }

    // MARK: - 读取

    /// 当前要显示的条目；存储页面和窗口关闭时为 nil。
    struct Request: Equatable {
        var search: ItemSearch
        var generation: Int
    }

    /// 当前筛选菜单的分面请求；刻意排除 `sort` 和 `limit`，避免改排序或点击「显示更多」重复跑四维分面聚合。
    struct FacetsRequest: Equatable {
        var search: ItemSearch
        var generation: Int
    }

    var facetsRequest: FacetsRequest? {
        guard isWindowOpen, let section, let scope = Self.scope(for: section) else { return nil }
        var filter = filterSelection.itemFilter(now: filterReferenceDate)
        if case .category(let key) = section {
            filter.category = key
        }
        return FacetsRequest(
            search: ItemSearch(
                query: query, in: scope, filter: filter, sort: nil, limit: 1,
                categoryKeys: CategoryName.keys(matching:)),
            generation: contentGeneration)
    }

    var request: Request? {
        guard isWindowOpen, let section, let scope = Self.scope(for: section) else { return nil }
        var filter = filterSelection.itemFilter(now: filterReferenceDate)
        if case .category(let key) = section {
            filter.category = key
        }
        return Request(
            search: ItemSearch(
                query: query, in: scope, filter: filter, sort: sort, limit: limit,
                categoryKeys: CategoryName.keys(matching:)),
            generation: contentGeneration)
    }

    private static func scope(for section: Section) -> ItemSearch.Scope? {
        switch section {
        case .library, .category: .zone(.library)
        case .collection(let id): .collection(id)
        case .recentlyDeleted: .recentlyDeleted
        case .clipboard: .zone(.clipboard)
        case .settings: nil
        }
    }

    /// 列标题的排序换成数据库的排序：结果可能比读取的条数多，不能只在内存中排列已经读到的条目。
    private var sort: ItemSearch.Sort {
        let fields: [(PartialKeyPath<ItemRow>, ItemSearch.Sort.Field)] = [
            (\ItemRow.sortTitle, .title), (\ItemRow.sortDate, .date), (\ItemRow.size, .size),
            (\ItemRow.sortKind, .kind), (\ItemRow.sortCategory, .category), (\ItemRow.sortSource, .source),
        ]
        guard let first = sortOrder.first, let field = fields.first(where: { $0.0 == first.keyPath })?.1 else {
            return .init(.date, ascending: false)
        }
        return .init(field, ascending: first.order == .forward)
    }

    func observe(_ request: Request) async {
        guard !Task.isCancelled, isWindowOpen, !isContentReleased, self.request == request else { return }
        let generation = contentGeneration
        do {
            for try await result in database.observeRows(request.search) {
                guard !Task.isCancelled, isWindowOpen, !isContentReleased,
                    generation == contentGeneration, self.request == request
                else { return }
                self.result = result
                highlight = request.search.highlight
                hasLoaded = true
                // 不在了的条目从选择中去掉
                let ids = Set(result.rows.map(\.id))
                if !selection.isSubset(of: ids) {
                    selection.formIntersection(ids)
                }
            }
        } catch is CancellationError {
        } catch {
            logger.error("observe rows failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// U-06：筛选菜单按当前搜索结果统计选项；离开页面或换筛选后丢弃旧结果，排序和翻页不重复查询。
    func observeFacets(_ request: FacetsRequest) async {
        guard !Task.isCancelled, self.facetsRequest == request else { return }
        do {
            for try await facets in database.observeFacets(request.search) {
                guard !Task.isCancelled, self.facetsRequest == request else { return }
                self.facets = facets
            }
        } catch is CancellationError {
        } catch {
            logger.error("observe facets failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func resetFilters() {
        filterSelection = .init()
    }

    /// 侧边栏「分类」：使用单条覆盖索引聚合查询，无需跑四维全量分面统计。
    func observeCategories() async {
        guard !Task.isCancelled, isWindowOpen, !isContentReleased else { return }
        let generation = contentGeneration
        do {
            for try await categories in database.observeCategoryCounts(in: .library) {
                guard !Task.isCancelled, isWindowOpen, !isContentReleased,
                    generation == contentGeneration
                else { return }
                self.categories = categories
            }
        } catch is CancellationError {
        } catch {
            logger.error("observe categories failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// U-07、MW-01：窗口打开期间观察整个库的计数，独立于浏览区的搜索与筛选。
    func observeSidebarCounts() async {
        guard !Task.isCancelled, isWindowOpen, !isContentReleased else { return }
        let generation = contentGeneration
        do {
            for try await counts in database.observeSidebarCounts() {
                guard !Task.isCancelled, generation == contentGeneration else { return }
                sidebarCounts = counts
            }
        } catch is CancellationError {
        } catch {
            logger.error("observe sidebar counts failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 结果比读到的多时，再读一页。
    func showMore() {
        limit += Self.pageSize
    }

    var hasMore: Bool { result.totalCount > result.rows.count }

    // MARK: - 选择

    /// 选中的条目，按列表中的顺序。
    var selectedItems: [Item] {
        result.rows.filter { selection.contains($0.id) }.map(\.item)
    }

    var primarySelectedRow: ItemRow? {
        guard selection.count == 1, let id = selection.first else { return nil }
        _ = result
        return rowByID[id]
    }

    /// 右键菜单作用的条目，按列表中的顺序。在选中的条目上右键时是全部选中的条目，否则只有这一个（同 Finder）。
    func items(forContextMenuOn ids: Set<Item.ID>) -> [Item] {
        result.rows.filter { ids.contains($0.id) }.map(\.item)
    }

    /// ⇧ 点击的起点：最近一次单击或 ⌘ 点击的条目。
    @ObservationIgnored private var anchor: Item.ID?

    /// 网格视图中点击（MW-01）：⌘ 点击加入或移出选择，⇧ 点击从起点选到这一个，否则只选中这一个。
    func click(_ id: Item.ID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if selection.contains(id) {
                selection.remove(id)
            } else {
                selection.insert(id)
            }
            anchor = id
        } else if modifiers.contains(.shift), let anchor,
            let start = result.rows.firstIndex(where: { $0.id == anchor }),
            let end = result.rows.firstIndex(where: { $0.id == id })
        {
            selection.formUnion(result.rows[min(start, end)...max(start, end)].map(\.id))
        } else {
            selection = [id]
            anchor = id
        }
    }

    func selectAll() {
        selection = Set(result.rows.map(\.id))
    }

    // MARK: - 当前位置

    var currentCollection: ItemCollection? {
        guard case .collection(let id) = section else { return nil }
        return collections.collection(id: id)
    }

    var isRecentlyDeleted: Bool { section == .recentlyDeleted }

    func perform(_ command: ItemCommand) {
        if case .quickLook(let item) = command {
            quickLook(item)
        } else {
            actions.perform(command)
        }
    }

    func quickLookSelected() {
        if let row = primarySelectedRow { quickLook(row.item) }
    }

    func quickLook(_ item: Item) {
        onQuickLook(item)
    }

    func fullItem(id: Item.ID) -> Item? {
        try? database.item(id: id)
    }

    func clearCache() {
        actions.clearCache { [weak self] in
            guard let self, !isContentReleased else { return }
            previews.releaseIdleCaches()
            // U-08：手动清理时窗口仍可浏览，释放旧任务后继续接收新的缩略图请求。
            previews.resumeLoading()
        }
    }

    func redirectToSettings(_ target: SettingsPage, from origin: SettingsPage, message: LocalizedStringResource) {
        settingsRedirect = SettingsRedirect(target: target, origin: origin, message: message)
        section = .settings(target)
    }

    func returnFromSettingsRedirect() {
        guard let origin = settingsRedirect?.origin else { return }
        settingsRedirect = nil
        section = .settings(origin)
    }

    func dismissSettingsRedirect() {
        settingsRedirect = nil
    }

    /// ST-24：侧边栏中新建集合，新建后选中它。
    func createCollection() async {
        if let collection = await actions.createCollection() {
            section = .collection(collection.id)
        }
    }

    /// 打开窗口时选中的位置（D-63）。已经在要去的地方时不动：窗口记着上次看的位置，只有侧边栏没有选中时才要选一个。
    func open(_ destination: Destination) {
        switch destination {
        case .content:
            openLastBrowserSection()
        case .lastViewed where section == nil:
            openLastBrowserSection()
        case .settings where !(section?.isSettings ?? false):
            section = .settings(lastSettingsPage)
        case .settingsPage(let page):
            section = .settings(page)
        default:
            break
        }
    }

    private func openLastBrowserSection() {
        // 上次浏览的集合可能已经删除了。
        if case .collection(let id) = lastBrowserSection, collections.collection(id: id) == nil {
            section = .library
        } else {
            section = lastBrowserSection
        }
    }

    /// 侧边栏中的集合被删除后回到「全部」。
    func collectionsDidChange() {
        if case .collection(let id) = lastBrowserSection, collections.collection(id: id) == nil {
            lastBrowserSection = .library
            selection = []
            query = ""
            filterSelection = .init()
            hasLoaded = false
        }
        if case .collection(let id) = section, collections.collection(id: id) == nil {
            section = .library
        }
    }
}

/// 列表视图的列按这些值排序（实际的排序由数据库完成，见 `ManagementModel.sort`）。
/// 排序用的键路径要能跨线程传递，所以不绑定主线程。
extension ItemRow {
    nonisolated var sortTitle: String { item.title }
    /// 「最近删除」中是删除的时间，其他位置是放进来的时间。
    nonisolated var sortDate: Date { item.deletedAt ?? item.createdAt }
    nonisolated var sortKind: Int { ItemKind.allCases.firstIndex(of: item.kind) ?? 0 }
    nonisolated var sortCategory: String { item.category ?? "" }
    nonisolated var sortSource: String { item.sourceAppName ?? "" }
}
