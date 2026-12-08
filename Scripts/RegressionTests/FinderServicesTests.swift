import AppKit
import Capture
import Core

@testable import Storage

/// ST-06：真实服务剪贴板 → FinderServices → Sheet 共用导入流程 → 内存数据库与临时内容库。
/// 不读写系统剪贴板，不使用用户文件，不启动采集或分类。
@main
enum FinderServicesTests {
    private static var checks = 0

    private final class Fixture {
        let root = URL.temporaryDirectory.appending(path: "wdrop-finder-services-\(UUID())")
        let pasteboard = NSPasteboard.withUniqueName()
        let database: AppDatabase
        let library: Library
        let sheet: SheetController
        let confirmation = ConfirmationController()
        var completed = 0
        lazy var provider = FinderServices { [unowned self] urls, zone in
            await sheet.receiveFinderFiles(urls, to: zone)
            completed += 1
        }

        init(forceConfirmation: Bool = false) throws {
            database = try AppDatabase.inMemory()
            var store = ContentStore(paths: AppPaths(root: root.appending(path: "library")))
            if forceConfirmation { store.isOnLibraryVolume = { _, _ in false } }
            library = Library(database: database, store: store)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            sheet = SheetController(
                library: library,
                recorder: ClipboardRecorder(
                    database: database, pasteboard: pasteboard, ownBundleID: "com.example.test"),
                collections: CollectionList(database: database), toast: ToastController(), confirmation: confirmation,
                environment: .init(pasteboard: pasteboard), onOpenSettings: {}, onOpenManager: {})
        }

        func file(_ name: String, contents: String = "original contents") throws -> URL {
            let url = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
            return url
        }

        func invoke(_ zone: Zone, urls: [URL], legacy: Bool = false) -> NSString? {
            pasteboard.clearContents()
            if legacy {
                pasteboard.setPropertyList(
                    urls.map { $0.path(percentEncoded: false) }, forType: .init("NSFilenamesPboardType"))
            } else {
                pasteboard.writeObjects(urls as [NSURL])
            }
            var error: NSString?
            if zone == .shelf {
                provider.addToShelf(pasteboard, userData: nil, error: &error)
            } else {
                provider.pinToLibrary(pasteboard, userData: nil, error: &error)
            }
            return error
        }

        func cleanUp() {
            confirmation.cancel()
            sheet.toast.dismiss()
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        Task { @MainActor in
            do {
                Preferences.registerDefaults()
                try await verifyShelfAndPasteboardLifetime()
                try await verifyLibraryAndFolders()
                try await verifyInvalidInput()
                try await verifyPartialFailure()
                try await verifyLargeFileCancellation()
                try await verifyQueuedConfirmations(cancelFirst: false)
                try await verifyQueuedConfirmations(cancelFirst: true)
                print("PASS: \(checks) Finder service regressions")
                app.terminate(nil)
            } catch {
                fail("Finder 服务回归失败：\(error)")
            }
        }
        app.run()
    }

    private static func verifyShelfAndPasteboardLifetime() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.file("中文 文件 #1.txt")
        let second = try fixture.file("second.txt")
        expect(fixture.provider.responds(to: NSSelectorFromString("addToShelf:userData:error:")), "暂存服务 selector 可调用")
        expect(fixture.provider.responds(to: NSSelectorFromString("pinToLibrary:userData:error:")), "钉住服务 selector 可调用")
        expect(fixture.invoke(.shelf, urls: [first]) == nil, "接受现代文件 URL 剪贴板")
        // 第二次请求在前一次异步导入执行前替换剪贴板，不能让前一次读到第二次的文件。
        expect(fixture.invoke(.shelf, urls: [second], legacy: true) == nil, "接受旧式文件路径数组")
        fixture.pasteboard.clearContents()
        await eventually { fixture.completed == 2 }
        let items = try fixture.database.items(in: .shelf)
        expect(Set(items.map(\.title)) == Set([first.lastPathComponent, second.lastPathComponent]), "两次请求各保留自己的文件")
        expect(items.allSatisfy { $0.storage == .reference && $0.bookmark != nil && $0.blobHash == nil }, "暂存只保存引用")
        expect(try fixture.database.items(in: .library).isEmpty, "暂存请求不能写入库")
        expect(try String(contentsOf: first, encoding: .utf8) == "original contents", "暂存不改动原文件")
        expect(!fixture.sheet.isShown, "后台导入不强制弹出 Sheet")
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first != nil {
            expect(items.allSatisfy { $0.sourceApp == "com.apple.finder" }, "来源记为 Finder，而非服务运行时的前台 App")
        }
    }

    private static func verifyLibraryAndFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.file("note.txt", contents: "file copy")
        let nested = try fixture.file("资料/sub/note.txt", contents: "nested copy")
        let folder = fixture.root.appending(path: "资料")
        expect(fixture.invoke(.library, urls: [first, folder]) == nil, "钉住接收文件和文件夹多选")
        await eventually { fixture.completed == 1 }
        let items = try fixture.database.items(in: .library)
        expect(items.count == 1, "多选只生成一个顶层堆")
        let stack = items[0]
        let children = try fixture.library.files(in: stack)
        expect(stack.storage == .copy && children.count == 2, "堆包含两个副本")
        expect(children.allSatisfy { $0.zone == .library && $0.storage == .copy && $0.blobHash != nil }, "每个子条目均为库内副本")
        expect(try fixture.database.items(in: .shelf).isEmpty, "钉住不遗留暂存条目")
        expect(try String(contentsOf: first, encoding: .utf8) == "file copy", "钉住保留原文件")
        expect(try String(contentsOf: nested, encoding: .utf8) == "nested copy", "钉住保留原文件夹内容")
        // 仅删除测试夹具的原文件，证明库中的副本独立存在。
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: folder)
        let output = fixture.root.appending(path: "export")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let exported = try fixture.library.export(stack, to: output)
        expect(exported.count == 2, "原文件移除后仍可完整导出")
        expect(try String(contentsOf: output.appending(path: "note.txt"), encoding: .utf8) == "file copy", "导出文件内容一致")
        expect(
            try String(contentsOf: output.appending(path: "资料/sub/note.txt"), encoding: .utf8) == "nested copy",
            "导出保留文件夹结构和内容")
    }

    private static func verifyInvalidInput() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for text in [nil, "https://example.com/file.txt", "/tmp/not-a-file-selection"] as [String?] {
            fixture.pasteboard.clearContents()
            if let text { fixture.pasteboard.setString(text, forType: .string) }
            var error: NSString?
            fixture.provider.addToShelf(fixture.pasteboard, userData: nil, error: &error)
            expect(error != nil, "空剪贴板或普通文本应返回服务错误")
        }
        expect(fixture.invoke(.library, urls: [URL(string: "https://example.com/file.txt")!]) != nil, "网页 URL 不能作为文件导入")
        // 让意外启动的任务有机会执行；拒绝输入后不得调用导入流程。
        try await Task.sleep(for: .milliseconds(50))
        expect(fixture.completed == 0, "无效输入不能启动导入")
        expect(try fixture.database.items(in: .shelf).isEmpty, "无效输入不产生暂存条目")
        expect(try fixture.database.items(in: .library).isEmpty, "无效输入不产生库条目")
    }

    private static func verifyPartialFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let valid = try fixture.file("keep.txt")
        let missing = fixture.root.appending(path: "missing.txt")
        expect(fixture.invoke(.library, urls: [valid, missing]) == nil, "服务接收请求，导入时处理失效文件")
        await eventually { fixture.completed == 1 }
        expect(try fixture.database.items(in: .library).isEmpty, "第二个文件失败时不留下半个堆")
        expect(try String(contentsOf: valid, encoding: .utf8) == "original contents", "部分失败保留全部原文件")
        let hash = try ContentHasher.hash(of: valid).hash
        expect(!fixture.library.store.contains(hash), "失败时回滚已复制的内容，空的分片目录可以保留")
    }

    private static func verifyLargeFileCancellation() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain([Preferences.Key.largeFileThresholdMB: 0], forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        let fixture = try Fixture(forceConfirmation: true)
        defer { fixture.cleanUp() }
        let original = try fixture.file("large.txt")
        expect(fixture.invoke(.library, urls: [original]) == nil, "接受需要确认的钉住请求")
        await eventually { fixture.sheet.isAskingConfirmation }
        expect(try fixture.database.items(in: .library).isEmpty, "确认前不得导入")
        fixture.confirmation.cancel()
        await eventually { fixture.completed == 1 }
        expect(try fixture.database.items(in: .library).isEmpty, "取消大文件询问后不创建条目")
        expect(try String(contentsOf: original, encoding: .utf8) == "original contents", "取消后原文件完整保留")
    }

    /// ST-06、ST-21：第二次调用不能取消第一个确认；取消第一项后，队列仍应继续处理第二项。
    private static func verifyQueuedConfirmations(cancelFirst: Bool) async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain([Preferences.Key.largeFileThresholdMB: 0], forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        let fixture = try Fixture(forceConfirmation: true)
        defer { fixture.cleanUp() }
        let first = try fixture.file("FIRST-REQUEST.txt")
        let second = try fixture.file("SECOND-REQUEST.txt")
        expect(fixture.invoke(.library, urls: [first]) == nil, "第一项请求排队成功")
        await eventually { fixture.sheet.isAskingConfirmation }
        guard let firstPanel = NSApp.keyWindow else { fail("没有第一项确认窗口") }
        expect(fixture.invoke(.library, urls: [second]) == nil, "第二项请求排队成功")
        fixture.pasteboard.clearContents()
        try await Task.sleep(for: .milliseconds(100))
        expect(fixture.completed == 0 && fixture.sheet.isAskingConfirmation, "尚未回答时两个请求都不能被自动取消")
        sendKey(to: firstPanel, cancel: cancelFirst)
        await eventually { fixture.completed == 1 && fixture.sheet.isAskingConfirmation }
        guard let secondPanel = NSApp.keyWindow else { fail("没有第二项确认窗口") }
        sendKey(to: secondPanel, cancel: false)
        await eventually { fixture.completed == 2 }
        let titles = Set(try fixture.database.items(in: .library).map(\.title))
        expect(
            titles
                == Set(cancelFirst ? [second.lastPathComponent] : [first.lastPathComponent, second.lastPathComponent]),
            "每次确认只作用于自己的文件，取消后队列继续")
        expect(try String(contentsOf: first, encoding: .utf8) == "original contents", "第一项原文件保留")
        expect(try String(contentsOf: second, encoding: .utf8) == "original contents", "第二项原文件保留")
    }

    private static func sendKey(to window: NSWindow, cancel: Bool) {
        let characters = cancel ? "\u{1B}" : "\r"
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: cancel ? 53 : 36)!
        NSApp.sendEvent(event)
    }

    private static func eventually(_ condition: () -> Bool) async {
        for _ in 0..<250 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail("等待 Finder 服务处理超时")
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
