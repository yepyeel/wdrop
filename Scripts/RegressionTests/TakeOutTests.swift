import AppKit
import Core
import SwiftUI

@testable import Storage

/// ST-32、D-43：用真实 ItemActions、数据库和临时文件验证 ⌘ 取出：Finder 在拖拽结束后才移动文件，
/// 松手后文件才被移走时也要取出；一直没有移走的条目保留。
@main
enum TakeOutTests {
    private static var checks = 0

    private final class Host: ItemActions.Host {
        var screen: NSScreen? { nil }
        var image: String?

        func showToast(_ message: LocalizedStringKey, systemImage: String, action: ToastController.Action?) {
            image = systemImage
        }
        func withConfirmation<T>(_ body: () async -> T) async -> T { await body() }
        func withTextEntry<T>(_ body: () async -> T) async -> T { await body() }
        func runModal<T>(_ body: () -> T) -> T { body() }
        func didHandOff() {}
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            do {
                try await verifyLateMove()
                try await verifyNotMoved()
                print("PASS: \(checks) take out regressions")
                app.terminate(nil)
            } catch {
                fail("取出回归测试失败：\(error)")
            }
        }
        app.run()
    }

    /// 准备一个库中的副本条目和它拖出时导出的文件。
    private static func prepare(_ name: String) throws -> (Library, Item, Library.DragExport, URL) {
        let root = URL.temporaryDirectory.appending(path: "wdrop-take-out-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = Library(
            database: try AppDatabase.inMemory(),
            store: ContentStore(paths: AppPaths(root: root.appending(path: "wdrop"))))
        let source = root.appending(path: name)
        try Data(name.utf8).write(to: source)
        let item = try library.addFiles([source], to: .library, as: .copy)
        return (library, item, try library.prepareFileDrag(item), root)
    }

    private static func actions(for library: Library, host: Host) -> ItemActions {
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        actions.host = host
        return actions
    }

    private static func verifyLateMove() async throws {
        let (library, item, export, root) = try prepare("late.txt")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Host()
        let actions = actions(for: library, host: host)

        actions.takeOut([export])
        try await Task.sleep(for: .milliseconds(150))
        expect(try library.database.item(id: item.id) != nil, "文件还在 outbox 中时不能取出")

        // 模拟 Finder 在拖拽结束后才把文件移走
        let destination = root.appending(path: "Destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        guard let exported = export.urls.first else { fail("拖出时没有导出文件") }
        try FileManager.default.moveItem(at: exported, to: destination.appending(path: exported.lastPathComponent))

        // 后台删除完成后，回到主线程才显示提示：等提示出现再检查，避免先看到数据库的变化
        await eventually { host.image != nil }
        expect(host.image == "tray.and.arrow.up", "取出后提示")
        expect(isGone(item, from: library), "松手后才移走的文件，条目也要取出")
        expect(
            FileManager.default.fileExists(atPath: destination.appending(path: "late.txt").path(percentEncoded: false)),
            "交给用户的文件保留")
    }

    private static func verifyNotMoved() async throws {
        let (library, item, export, root) = try prepare("kept.txt")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Host()
        let actions = actions(for: library, host: host)

        actions.takeOut([export])
        try await Task.sleep(for: .milliseconds(1_600))

        expect(try library.database.item(id: item.id) != nil, "文件没有被移走时条目保留")
        expect(host.image == nil, "没有取出时不提示")
    }

    private static func isGone(_ item: Item, from library: Library) -> Bool {
        do {
            return try library.database.item(id: item.id) == nil
        } catch {
            return false
        }
    }

    private static func eventually(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail("等待取出超时：松手后才移走的文件没有被核对到")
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
