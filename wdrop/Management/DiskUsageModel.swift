import Observation
import Storage

/// ST-53：后台读取磁盘占用，只接收最近一次且未取消的读取结果。
@Observable
final class DiskUsageModel {
    private(set) var usage: DiskUsage?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private let read: @Sendable (Library) async -> DiskUsage

    init(
        read: @escaping @Sendable (Library) async -> DiskUsage = { library in
            await Task.detached(priority: .utility) { library.diskUsage() }.value
        }
    ) {
        self.read = read
    }

    func refresh(_ library: Library) async {
        revision += 1
        let requestedRevision = revision
        let usage = await read(library)
        // 页面关闭或新一轮刷新已开始时，旧读取即使稍后完成也不能覆盖结果。
        guard !Task.isCancelled, revision == requestedRevision else { return }
        self.usage = usage
    }
}
