import Core
import Foundation
import Storage

/// ST-53：明确控制后台读取的完成顺序，验证旧结果和取消结果不会覆盖清理后的数字。
@main
enum DiskUsageTests {
    private actor Reads {
        var pending: [CheckedContinuation<DiskUsage, Never>] = []

        func read() async -> DiskUsage {
            await withCheckedContinuation { pending.append($0) }
        }

        func count() -> Int { pending.count }

        func finish(_ index: Int, content: Int64) {
            var usage = DiskUsage()
            usage.content = content
            pending[index].resume(returning: usage)
        }
    }

    static func main() async throws {
        let library = Library(
            database: try AppDatabase.inMemory(),
            store: ContentStore(paths: AppPaths(root: URL.temporaryDirectory.appending(path: UUID().uuidString))))
        let reads = Reads()
        let model = DiskUsageModel { _ in await reads.read() }

        let beforeCleanup = Task { await model.refresh(library) }
        await waitForRead(1, in: reads)
        let afterCleanup = Task { await model.refresh(library) }
        await waitForRead(2, in: reads)
        await reads.finish(1, content: 0)
        await afterCleanup.value
        expect(model.usage?.content == 0, "清理后的读取先返回时，显示已释放的空间")
        await reads.finish(0, content: 1_048_576)
        await beforeCleanup.value
        expect(model.usage?.content == 0, "清理前的旧读取迟到，不能覆盖新结果")

        let cancelled = Task { await model.refresh(library) }
        await waitForRead(3, in: reads)
        cancelled.cancel()
        await reads.finish(2, content: 2_097_152)
        await cancelled.value
        expect(model.usage?.content == 0, "窗口关闭等原因取消的读取不能回写")

        let reopened = Task { await model.refresh(library) }
        await waitForRead(4, in: reads)
        await reads.finish(3, content: 512)
        await reopened.value
        expect(model.usage?.content == 512, "取消后重新打开，仍能读取最新占用")
        print("PASS: 4 disk usage regressions")
    }

    private static func waitForRead(_ count: Int, in reads: Reads) async {
        for _ in 0..<150 {
            if await reads.count() == count { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fail("等待读取开始超时")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}
