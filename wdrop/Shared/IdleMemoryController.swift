import Foundation

/// SH-11、D-97：两个浏览界面都关闭后等待一段时间，再释放可重新加载的内容。
/// 只把真正关闭算作闲置；拖出时暂时让开的底部栏仍由调用方报告为打开。
final class IdleMemoryController {
    static let defaultDelay: Duration = .seconds(30)

    private let delay: Duration
    private let isInUse: () -> Bool
    private let release: () -> Void
    private var task: Task<Void, Never>?
    private var generation = 0
    private(set) var releaseCount = 0

    init(
        delay: Duration = defaultDelay,
        isInUse: @escaping () -> Bool,
        release: @escaping () -> Void
    ) {
        self.delay = delay
        self.isInUse = isInUse
        self.release = release
    }

    func activityChanged() {
        generation &+= 1
        task?.cancel()
        task = nil
        guard !isInUse() else { return }
        let generation = generation
        let delay = delay
        task = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, generation == self.generation, !self.isInUse() else { return }
            self.task = nil
            self.release()
            self.releaseCount &+= 1
        }
    }
}
