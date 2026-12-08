import AppKit
import Core
import Search
import Storage
import SwiftUI

/// SE-01：用 500 条虚构内容和真正的卡片视图检查搜索切换，不读取用户数据或系统剪贴板。
@main
enum SearchInteractionTests {
    private static var checks = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            do {
                try await verifySearch()
                print("PASS: \(checks) search interaction regressions")
                app.terminate(nil)
            } catch {
                fail("搜索交互回归失败：\(error)")
            }
        }
        app.run()
    }

    private static func verifySearch() async throws {
        let root = URL.temporaryDirectory.appending(path: "wdrop-search-ui-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase.inMemory()
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        let paragraphs = String(repeating: "Example content for a card.\n", count: 60)
        for index in 0..<SheetCards.limit {
            let text = index.isMultiple(of: 20) ? "\(paragraphs)needle \(index)" : "ordinary \(index)\n\(paragraphs)"
            _ = try database.insert(
                Item(
                    zone: .clipboard, kind: .text, title: "Sample \(index)",
                    searchText: text))
        }

        let cards = SheetCards(library: library)
        let collections = CollectionList(database: database)
        var observation = Task { await cards.observe(filter("")) }
        defer { observation.cancel() }
        await eventually("初始卡片加载") { cards.items.count == SheetCards.limit }
        expect(
            cards.items.allSatisfy { $0.searchText.count == ItemRow.textLength && cards.isTextTruncated(for: $0.id) },
            "普通浏览的 500 张卡片只持有文本开头，并保留截短标记")

        let host = NSHostingView(
            rootView: CardRow(
                cards: cards, isCommandHeld: false, tab: .clipboard, libraryView: .all,
                collections: collections))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: CGRect(x: 80, y: 160, width: 1_200, height: 280),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        await eventually("卡片实际布局") { cards.cardFrames.count >= 4 }
        try await Task.sleep(for: .milliseconds(400))

        for query in ["ordinary", "", "needle", "", "ordinary"] {
            // SE-01：先滚到末尾再搜，覆盖旧实现一边替换结果一边长距离动画滚回首项的情况。
            guard let scroll = scrollView(in: host), let document = scroll.documentView else {
                fail("找不到卡片滚动容器")
            }
            scroll.contentView.scroll(to: CGPoint(x: document.bounds.maxX - scroll.contentSize.width, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(400))
            observation.cancel()
            let started = ContinuousClock.now
            observation = Task { await cards.observe(filter(query)) }
            var last = started
            var longestGap = Duration.zero
            var peakFrames = 0
            var resultsReady: Duration?
            repeat {
                try await Task.sleep(for: .milliseconds(5))
                let now = ContinuousClock.now
                longestGap = max(longestGap, last.duration(to: now))
                last = now
                peakFrames = max(peakFrames, cards.cardFrames.count)
                if cards.highlight == SearchHighlight(query), resultsReady == nil {
                    resultsReady = started.duration(to: now)
                }
            } while started.duration(to: .now) < .milliseconds(500)
            print(
                "MEASURE query=\(query.isEmpty ? "<empty>" : query) "
                    + "results_ms=\(milliseconds(resultsReady ?? .zero)) "
                    + "main_gap_ms=\(milliseconds(longestGap)) peak_cards=\(peakFrames)")
            let expectedCount = query.isEmpty ? 500 : query == "needle" ? 25 : 475
            expect(cards.items.count == expectedCount, "\(query)：搜索结果完整")
            expect(cards.selectedItem?.id == cards.items.first?.id, "\(query)：新结果选中第一项")
            expect(cards.highlight == SearchHighlight(query), "\(query)：高亮和结果同步")
            if query == "needle" {
                expect(cards.items.allSatisfy { !$0.searchText.contains(query) }, "全文能搜到 1,000 字之后的匹配")
            }
            if let first = cards.items.first, let frame = cards.cardFrames[first.id], let viewport = cards.cardViewport
            {
                expect(
                    viewport.contains(CGPoint(x: frame.midX, y: frame.midY)),
                    "\(query)：搜索后首项完整可见；frame=\(frame), viewport=\(viewport)")
                expect(cards.item(at: CGPoint(x: frame.midX, y: frame.midY))?.id == first.id, "\(query)：拖拽命中首项")
            } else {
                fail("搜索后首项没有布局")
            }
        }

        cards.moveSelection(by: 1)
        expect(cards.selection == cards.items[1].id, "搜索后方向键仍能移动选择")
        cards.moveSelection(by: 1, extending: true)
        expect(cards.selectedIDs == Array(cards.items[1...2].map(\.id)), "搜索后 ⇧ 方向键仍能多选")
        let selected = cards.selectedIDs
        _ = try database.insert(Item(zone: .clipboard, kind: .text, title: "New ordinary", searchText: "ordinary"))
        await eventually("新增条目更新结果") { cards.items.count == 476 }
        expect(cards.selectedIDs == selected, "真实新增条目保留已有选择")
        verifySelectionOrder(cards)

        observation.cancel()
        observation = Task { await cards.observe(filter("no-such-search-result")) }
        await eventually("空结果清除选择") { cards.items.isEmpty && cards.selection == nil && cards.selectedIDs.isEmpty }
        cards.clearMultipleSelection()
        expect(cards.selection == nil && cards.selectedIDs.isEmpty, "空结果中清除多选不会产生选择")
        observation.cancel()
        observation = Task { await cards.observe(filter("needle")) }
        await eventually("空结果之后可以继续搜索") { cards.items.count == 25 && cards.selection == cards.items.first?.id }
        // SE-01：连续输入时，已取消的观察不能写回过期结果。
        observation.cancel()
        let latestSelection = cards.selectedIDs
        let cancelled = Task { await cards.observe(filter("ordinary")) }
        cancelled.cancel()
        await cancelled.value
        expect(cards.highlight == SearchHighlight("needle"), "已取消的查询不覆盖最新结果")
        expect(cards.selectedIDs == latestSelection, "已取消的查询不清除最新选择")

        let collection = try database.createCollection(named: "Test")
        let earlier = try database.insert(
            Item(
                zone: .library, kind: .text, title: "Earlier", searchText: paragraphs,
                createdAt: .now.addingTimeInterval(-60)))
        let later = try database.insert(Item(zone: .library, kind: .text, title: "Later", searchText: paragraphs))
        try database.addItems([earlier.id, later.id], to: collection.id)
        observation = Task {
            await cards.observe(.init(tab: .library, libraryView: .collection(collection.id), query: ""))
        }
        await eventually("集合的两张卡片只持有文本开头") {
            cards.items.map(\.id) == [later.id, earlier.id]
                && cards.items.allSatisfy { $0.searchText.count == ItemRow.textLength }
        }

        observation.cancel()
        try database.markDeleted([later.id], at: .now.addingTimeInterval(-60))
        try database.markDeleted([earlier.id])
        observation = Task { await cards.observe(.init(tab: .library, libraryView: .recentlyDeleted, query: "")) }
        await eventually("最近删除按删除时间排序，也只持有文本开头") {
            cards.items.map(\.id) == [earlier.id, later.id]
                && cards.items.allSatisfy { $0.searchText.count == ItemRow.textLength }
        }
    }

    /// U-02、CB-25：选择顺序可以与列表顺序不同，取消多选后保留当前项并重置扩选起点。
    private static func verifySelectionOrder(_ cards: SheetCards) {
        let ids = cards.items.prefix(4).map(\.id)
        cards.select(ids[2])
        cards.click(ids[0], modifiers: .command)
        cards.click(ids[1], modifiers: .command)
        expect(ids.map { cards.selectionOrder(of: $0) } == [2, 3, 1, nil], "按粘贴顺序编号，未选中没有编号")
        cards.click(ids[0], modifiers: .command)
        expect(cards.selectionOrder(of: ids[1]) == 2, "移除中间项后重新连续编号")
        cards.clearMultipleSelection()
        expect(cards.selection == ids[1] && cards.selectedIDs == [ids[1]], "清除多选时只保留当前项")
        expect(cards.selectionOrder(of: ids[1]) == nil, "单选时没有编号")
        cards.moveSelection(by: 1, extending: true)
        expect(cards.selectedIDs == [ids[1], ids[2]], "下一次扩选从保留的卡片开始")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private static func filter(_ query: String) -> SheetCards.Filter {
        .init(tab: .clipboard, libraryView: .all, query: query)
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }

    private static func eventually(_ message: String, _ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() {
                checks += 1
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail(message)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fail(message) }
        checks += 1
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}
