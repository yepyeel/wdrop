import AppKit
import Core
import Search
import Storage

/// MW-01、D-61、D-63：用真实的管理模型和内存数据库验证区域切换，不读取剪贴板或用户数据。
@main
enum ManagementNavigationTests {
    private static var checks = 0

    static func main() async throws {
        _ = NSApplication.shared
        let database = try AppDatabase.inMemory()
        let collection = try database.createCollection(named: "Invoices")
        let item = try database.insert(Item(zone: .library, kind: .text, title: "invoice"))
        try database.addItems([item.id], to: collection.id)
        let library = Library(
            database: database,
            store: ContentStore(paths: AppPaths(root: URL.temporaryDirectory.appending(path: UUID().uuidString))))
        let collections = CollectionList(database: database)
        await eventually { collections.collection(id: collection.id) != nil }
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        let model = ManagementModel(
            library: library, collections: collections, actions: actions, previews: PreviewLoader(library: library))
        model.isWindowOpen = true
        model.section = .collection(collection.id)
        model.query = "invoice"
        let request = model.request!
        let observation = Task { await model.observe(request) }
        await eventually { model.hasLoaded }
        observation.cancel()
        await observation.value
        model.selection = [item.id]
        model.showMore()

        model.area = .settings
        expect(model.section == .settings(.general), "第一次切换到设置应打开通用")
        expect(model.request == nil, "设置不发起条目查询")
        model.section = .settings(.classification)
        model.open(.lastViewed)
        expect(model.section == .settings(.classification), "管理与设置入口保留当前设置位置")
        model.area = .content
        expect(model.section == .collection(collection.id), "返回内容管理应恢复集合")
        expect(model.query == "invoice", "往返设置应保留搜索词")
        expect(model.selection == [item.id], "往返设置应保留选中项")
        expect(model.limit == 2 * ManagementModel.pageSize, "往返设置应保留已加载的页数")
        expect(model.hasLoaded && model.result.rows.map(\.id) == [item.id], "往返设置应保留已显示结果")
        model.open(.settings)
        expect(model.section == .settings(.classification), "⌘, 应打开上次看的设置页")
        model.area = .content
        model.section = .clipboard
        expect(model.query.isEmpty && model.selection.isEmpty, "换浏览位置应清空旧搜索和选择")
        expect(model.limit == ManagementModel.pageSize && !model.hasLoaded, "换浏览位置应重新加载第一页")

        model.section = .collection(collection.id)
        model.query = "invoice"
        model.selection = [item.id]
        model.area = .settings
        try database.deleteCollection(collection.id)
        await eventually { collections.collection(id: collection.id) == nil }
        model.collectionsDidChange()
        expect(model.area == .settings, "后台集合变化不能把用户带离设置")
        model.area = .content
        expect(model.section == .library, "记住的集合已删除时应回到全部")
        expect(model.query.isEmpty && model.selection.isEmpty, "集合已删除时不能保留失效的筛选和选择")

        print("PASS: \(checks) management navigation regressions")
    }

    private static func eventually(_ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail("等待数据库观察结果超时")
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
