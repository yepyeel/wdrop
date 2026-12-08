import AppKit
import Testing

@testable import Capture

@MainActor
struct PasteboardMonitorTests {
    @Test func reportsChangesAfterStart() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("before start", forType: .string)

        let monitor = PasteboardMonitor(pasteboard: pasteboard, activeInterval: .milliseconds(20), idleTime: { 0 })
        var changes: [Int] = []
        monitor.onChange = { changes.append($0) }
        monitor.start()
        defer { monitor.stop() }

        try await Task.sleep(for: .milliseconds(100))
        #expect(changes.isEmpty, "开始之前已经在剪贴板中的内容不算变化")

        pasteboard.clearContents()
        pasteboard.setString("after start", forType: .string)
        try await Task.sleep(for: .milliseconds(100))

        #expect(changes == [pasteboard.changeCount])
    }

    @Test func stopsReportingAfterStop() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let monitor = PasteboardMonitor(pasteboard: pasteboard, activeInterval: .milliseconds(20), idleTime: { 0 })
        var changeCount = 0
        monitor.onChange = { _ in changeCount += 1 }
        monitor.start()
        monitor.stop()

        pasteboard.clearContents()
        pasteboard.setString("ignored", forType: .string)
        try await Task.sleep(for: .milliseconds(100))

        #expect(changeCount == 0)
        #expect(!monitor.isRunning)
    }

    /// CB-12：取消正在 sleep 的轮询后，不能再处理一次剪贴板变化。
    @Test func stoppingWhileWaitingDoesNotReportNewContent() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let (polls, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let monitor = PasteboardMonitor(
            pasteboard: pasteboard, activeInterval: .seconds(60),
            idleTime: {
                continuation.yield(())
                return 0
            })
        var changes = 0
        monitor.onChange = { _ in changes += 1 }
        monitor.start()
        defer { monitor.stop() }
        var iterator = polls.makeAsyncIterator()
        // 等待轮询真正进入 sleep，避免只测试尚未开始执行就取消的情况。
        await iterator.next()

        monitor.stop()
        pasteboard.clearContents()
        pasteboard.setString("copied after stop", forType: .string)
        try await Task.sleep(for: .milliseconds(100))

        #expect(changes == 0)
    }
}

@MainActor
struct PasteboardMonitorIntervalTests {
    /// CB-01：1 分钟没有键鼠操作后，改为每 2 s 检查一次。
    @Test func slowsDownWhenIdle() {
        var idle: TimeInterval = 5
        let monitor = PasteboardMonitor(idleTime: { idle })
        #expect(monitor.currentInterval == .milliseconds(500))

        idle = 61
        #expect(monitor.currentInterval == .seconds(2))
    }
}
