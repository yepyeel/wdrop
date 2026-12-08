import AppKit
import Core
import GRDB
import SwiftUI

@testable import Storage

/// ST-24、D-38：用真实 ItemActions、数据库和临时文件验证部分失败后的集合与撤销。
@main
enum CollectionInteractionTests {
    private static var checks = 0

    private final class Host: ItemActions.Host {
        var screen: NSScreen? { nil }
        var action: ToastController.Action?
        var image: String?

        func showToast(_ message: LocalizedStringKey, systemImage: String, action: ToastController.Action?) {
            image = systemImage
            self.action = action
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
                try await verifyPartialFailure(collectionFails: false)
                try await verifyPartialFailure(collectionFails: true)
                try await verifyCancellation()
                print("PASS: \(checks) collection interaction regressions")
                app.terminate(nil)
            } catch {
                fail("集合回归测试失败：\(error)")
            }
        }
        app.run()
    }

    private static func verifyPartialFailure(collectionFails: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-collection-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        let collection = try database.createCollection(named: "Work")
        let existing = try database.insert(Item(zone: .library, kind: .text, title: "existing"))
        try database.addItems([existing.id], to: collection.id)
        let shelf = try database.insert(Item(zone: .shelf, kind: .text, title: "shelf"))
        let clipboard = try database.insert(Item(zone: .clipboard, kind: .text, title: "clipboard"))
        let rejected = try database.insert(Item(zone: .shelf, kind: .text, title: "rejected"))
        try await database.writer.write { db in
            if collectionFails {
                try db.execute(
                    sql: """
                        CREATE TRIGGER reject_collection BEFORE INSERT ON collectionItem
                        BEGIN SELECT RAISE(ABORT, 'test collection failure'); END
                        """)
            } else {
                try db.execute(
                    sql: """
                        CREATE TRIGGER reject_pin BEFORE UPDATE OF zone ON item
                        WHEN OLD.title = 'rejected' AND NEW.zone = 'library'
                        BEGIN SELECT RAISE(ABORT, 'test pin failure'); END
                        """)
            }
        }
        let host = Host()
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        actions.host = host
        actions.perform(.addToCollection([existing, shelf, clipboard, rejected], collection))
        await eventually { host.action != nil }

        expect(host.image == "exclamationmark.triangle", "失败提示必须保留，并带撤销按钮")
        expect(try database.item(id: shelf.id)?.zone == .library, "前面的暂存条目已成功钉住")
        expect(try database.item(id: clipboard.id)?.zone == .library, "前面的剪贴板条目已成功钉住")
        expect(
            try database.collectionIDs(containingAll: [shelf.id]).contains(collection.id) == !collectionFails,
            "钉住部分失败时成功项应加入集合；集合写入失败时不留下成员")
        if !collectionFails {
            expect(try database.item(id: rejected.id)?.zone == .shelf, "失败的条目留在原区域")
        }

        actions.undoAction?()
        expect(try database.item(id: shelf.id)?.zone == .shelf, "撤销后暂存条目回到暂存")
        expect(try database.item(id: clipboard.id)?.zone == .clipboard, "撤销后剪贴板条目回到剪贴板")
        expect(try database.item(id: rejected.id)?.zone == .shelf, "撤销后所有新钉住的条目均回到原区域")
        expect(try database.collectionIDs(containingAll: [shelf.id]).isEmpty, "撤销应移除本次集合记录")
        expect(
            try database.collectionIDs(containingAll: [existing.id]) == [collection.id],
            "撤销不能移除原来就有的集合成员")
    }

    private static func verifyCancellation() async throws {
        let database = try AppDatabase.inMemory()
        let root = URL.temporaryDirectory.appending(path: "wdrop-collection-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var store = ContentStore(paths: AppPaths(root: root.appending(path: "wdrop")))
        // 在第二个文件真正开始复制时抛出与进度取消相同的错误，前一个使用真实的复制和数据库操作。
        store.isOnLibraryVolume = { source, _ in
            if source.lastPathComponent == "cancel.txt" { throw CancellationError() }
            return true
        }
        let library = Library(database: database, store: store)
        let collection = try database.createCollection(named: "Work")
        let items = try ["first.txt", "cancel.txt", "last.txt"].map { name in
            let source = root.appending(path: name)
            try Data(name.utf8).write(to: source)
            return try library.addFiles([source], to: .shelf, as: .reference)
        }
        UserDefaults.standard.setVolatileDomain(
            [Preferences.Key.pinConvertsReferences: true, Preferences.Key.largeFileThresholdMB: 100],
            forName: UserDefaults.argumentDomain)
        let host = Host()
        let actions = ItemActions(
            library: library, confirmation: ConfirmationController(), progressToast: ProgressToastController())
        actions.host = host
        actions.perform(.addToCollection(items, collection))
        await eventually { host.action != nil }

        expect(host.image == "xmark.circle", "取消提示必须保留，并带撤销按钮")
        expect(try database.collectionIDs(containingAll: [items[0].id]) == [collection.id], "取消前成功项仍入集合")
        for item in items.dropFirst() {
            expect(try database.item(id: item.id)?.zone == .shelf, "取消的条目和后续条目不能被钉住")
        }
        actions.undoAction?()
        expect(try database.item(id: items[0].id)?.zone == .shelf, "取消后仍能撤销之前成功的钉住")
        expect(try database.collectionIDs(containingAll: [items[0].id]).isEmpty, "取消后的撤销应移除集合记录")
        for item in items {
            expect(FileManager.default.fileExists(atPath: item.lastKnownPath!), "原始文件始终保留")
        }
    }

    private static func eventually(_ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail("等待集合操作完成超时，可能丢失了撤销入口")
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
