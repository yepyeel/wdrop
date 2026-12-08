import AppKit
import Observation

/// 底部 Sheet 的界面状态。
@Observable
final class SheetModel {
    /// 区域标签（PRD-01 §3）。原始值用于记住上次使用的标签（SH-09）。
    enum Tab: String, CaseIterable {
        case clipboard, shelf, library
    }

    /// 「库」标签下拉菜单中的视图（PRD-01 §3、MW-02）：全部、某个集合（ST-24）或最近删除。
    enum LibraryView: Hashable {
        case all, recentlyDeleted
        /// 集合的 `ItemCollection.ID`。这个文件不依赖 Core，回归测试可以单独编译它（Scripts/test-sheet-focus.sh）。
        case collection(UUID)
    }

    /// 搜索框中的文字。
    var query = ""

    /// 当前的区域标签。
    private(set) var tab = Tab.clipboard

    /// 「库」标签当前的视图。离开「库」标签时回到「全部」。
    private(set) var libraryView = LibraryView.all

    /// Sheet 是否处于弹出状态。弹出和收起动画由它驱动（PRD-01 §8）。
    var isPresented = false

    /// 搜索框当前是否有焦点，由视图同步过来。
    var isSearchFocused = false

    /// 按住 ⌘ 时前 9 张卡片显示序号（D-25）。
    var isCommandHeld = false

    /// D-24：有焦点或有搜索词时，搜索框展开；否则收起成放大镜。
    var isSearchExpanded: Bool { isSearchFocused || !query.isEmpty }

    /// 每次请求聚焦搜索框加 1，视图据此设置焦点。
    private(set) var searchFocusRequest = 0

    /// 每次请求让搜索框失去焦点加 1，视图据此取消焦点。
    private(set) var searchBlurRequest = 0

    /// PRD-01 §6.1：焦点恢复前可能收到多个字符键，按顺序重放，交给输入法处理。
    @ObservationIgnored private var pendingKeyEvents: [NSEvent] = []

    /// SH-01、D-24：弹出时打开「剪贴板」标签（SH-09：或上次使用的标签，SH-02：或快捷键对应的标签），
    /// SH-11：同标签保留搜索和库视图；切换标签时重置。搜索框不占输入焦点。
    func resetForPresentation(opening tab: Tab = .clipboard) {
        if self.tab != tab {
            libraryView = .all
            query = ""
        }
        self.tab = tab
        isCommandHeld = false
        cancelPendingSearchInput()
        isSearchFocused = false
        searchBlurRequest += 1
    }

    func select(_ tab: Tab) {
        self.tab = tab
        if tab != .library {
            libraryView = .all
        }
    }

    /// 从「库」标签的下拉菜单选择视图。
    func showLibrary(_ view: LibraryView) {
        tab = .library
        libraryView = view
    }

    /// PRD-01 §6.1：⇥ / ⇧⇥ 切换区域标签，到头后循环。
    func cycleTab(by offset: Int) {
        let tabs = Tab.allCases
        let index = tabs.firstIndex(of: tab) ?? 0
        select(tabs[(index + offset + tabs.count) % tabs.count])
    }

    /// 请求聚焦搜索框；`event` 是聚焦后需要补发的按键。
    func requestSearchFocus(replaying event: NSEvent? = nil) {
        if let event {
            pendingKeyEvents.append(event)
        }
        searchFocusRequest += 1
    }

    /// 搜索框获得焦点后由视图调用。
    func searchDidFocus() {
        let events = pendingKeyEvents
        pendingKeyEvents.removeAll()
        for event in events {
            event.window?.sendEvent(event)
        }
    }

    /// D-24：清空搜索词，搜索框失去焦点并收起。
    func collapseSearch() {
        query = ""
        cancelPendingSearchInput()
        searchBlurRequest += 1
    }

    /// SH-06：收起后不再把尚未输入的字符送进下一次打开的搜索框。
    func cancelPendingSearchInput() {
        pendingKeyEvents.removeAll()
    }
}
