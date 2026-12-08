import AppKit
import Core
import Foundation
import Storage

/// PRD-02 §10：重复显示、挂载事件、暂存/库/剪贴板/堆，以及检查期间再次发生事件。
@main
enum ReferenceHealthTests {
    private static var checks = 0

    static func main() async throws {
        try await redisplayChecksAgain()
        try await volumeEventsRefreshEveryZone()
        try await eventsDuringARefreshAreNotLost()
        print("PASS: \(checks) reference health regressions")
    }

    private final class Fixture {
        let root = URL.temporaryDirectory.appending(path: "wdrop-reference-\(UUID())")
        let library: Library

        init() throws {
            library = Library(database: try AppDatabase.inMemory(), store: ContentStore(paths: AppPaths(root: root)))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        isolated deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ name: String) throws -> URL {
            let url = root.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }
    }

    private static func redisplayChecksAgain() async throws {
        let f = try Fixture()
        let source = try f.file("redisplay.txt")
        let reference = try f.library.addFiles([source], to: .shelf, as: .reference)
        let previews = PreviewLoader(library: f.library)
        await previews.checkHealthIfNeeded(of: reference)
        try expect(f.library.database.item(id: reference.id)?.health == .ok, "首次显示正常")
        try FileManager.default.removeItem(at: source)
        await previews.checkHealthIfNeeded(of: reference)
        try expect(f.library.database.item(id: reference.id)?.health == .missing, "同一 ID 再次显示必须重新检查")
        _ = try f.file("redisplay.txt")
        await previews.checkHealthIfNeeded(of: reference)
        try expect(f.library.database.item(id: reference.id)?.health == .ok, "文件恢复后不用重启即可恢复正常")
    }

    private static func volumeEventsRefreshEveryZone() async throws {
        let f = try Fixture()
        let center = NotificationCenter()
        let monitor = ReferenceHealthMonitor(library: f.library, center: center)
        var roots: [Item] = []
        var sources: [URL] = []
        for zone in Zone.allCases {
            let file = try f.file("\(zone.rawValue).txt")
            roots.append(try f.library.addFiles([file], to: zone, as: .reference))
            sources.append(file)
        }
        let stackFiles = try [f.file("stack-a.txt"), f.file("stack-b.txt")]
        roots.append(try f.library.addFiles(stackFiles, to: .shelf, as: .reference))
        sources += stackFiles
        var members: [Item] = []
        for root in roots { members += try f.library.files(in: root) }
        for var item in members {
            // 不创建 /Volumes 下的假目录；只把最后已知的位置设成未挂载卷。
            // 书签仍指向临时文件，文件在时优先解析书签，文件不在时报告 unavailable。
            item.lastKnownPath = "/Volumes/WdropMissing-\(UUID())/\(item.title)"
            try f.library.database.update(item)
        }
        for file in sources { try FileManager.default.removeItem(at: file) }
        center.post(name: NSWorkspace.didUnmountNotification, object: nil)
        try await eventually("卸载事件刷新所有区域及整堆") {
            try (roots + members).allSatisfy { try f.library.database.item(id: $0.id)?.health == .unavailable }
        }
        for file in sources { try Data(file.lastPathComponent.utf8).write(to: file) }
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        try await eventually("挂载事件恢复所有区域及整堆") {
            try (roots + members).allSatisfy { try f.library.database.item(id: $0.id)?.health == .ok }
        }
        for file in sources {
            try expect(Data(contentsOf: file) == Data(file.lastPathComponent.utf8), "状态检查不改文件内容")
        }
        withExtendedLifetime(monitor) {}
    }

    private actor DelayedRefresh {
        private var continuation: CheckedContinuation<Void, Never>?
        var connected = true
        var applied = true
        var starts = 0
        var finishes = 0
        var active = 0
        var maximumActive = 0

        func run() async {
            starts += 1
            active += 1
            maximumActive = max(maximumActive, active)
            let snapshot = connected
            if starts == 1 { await withCheckedContinuation { continuation = $0 } }
            applied = snapshot
            active -= 1
            finishes += 1
        }

        func disconnect() { connected = false }
        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private static func eventsDuringARefreshAreNotLost() async throws {
        let center = NotificationCenter()
        let delayed = DelayedRefresh()
        var monitor: ReferenceHealthMonitor? = ReferenceHealthMonitor(center: center) { await delayed.run() }
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        try await eventuallyAsync("第一次检查已开始") { await delayed.starts == 1 }
        await delayed.disconnect()
        center.post(name: NSWorkspace.didUnmountNotification, object: nil)
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        center.post(name: NSWorkspace.didUnmountNotification, object: nil)
        await delayed.release()
        try await eventuallyAsync("检查中的连续事件必须补查最终状态") { await delayed.finishes == 2 }
        let applied = await delayed.applied
        let maximum = await delayed.maximumActive
        try expect(!applied, "旧的在线结果不能成为最终状态")
        try expect(maximum == 1, "后台检查不能并行倒序覆盖")
        withExtendedLifetime(monitor) {}
        monitor = nil
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        let starts = await delayed.starts
        try expect(starts == 2, "销毁监听器后移除通知观察")
    }

    private static func eventually(_ message: String, _ condition: () throws -> Bool) async throws {
        for _ in 0..<200 {
            if try condition() {
                checks += 1
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw Failure(message: message)
    }

    private static func eventuallyAsync(_ message: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() {
                checks += 1
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw Failure(message: message)
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
        checks += 1
    }

    private struct Failure: Error { let message: String }
}
