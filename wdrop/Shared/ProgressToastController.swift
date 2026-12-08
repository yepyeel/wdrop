import AppKit
import Observation
import SwiftUI

/// ST-52：复制大文件时屏幕底部的进度提示，带「取消」按钮。操作超过半秒才显示，小文件不会闪一下。
///
/// 和 `ToastController` 一样不成为 key window，前台 App 继续接收键盘输入。
/// 同时有多个操作时（后面的在等前面的完成）每个一行。
final class ProgressToastController {
    @Observable
    final class Model {
        fileprivate(set) var entries: [Entry] = []
    }

    struct Entry: Identifiable {
        let id: UUID
        let title: LocalizedStringKey
        let systemImage: String
        let progress: Progress
        var fraction: Double = 0
        var isCancelling = false
    }

    private static let showDelay: Duration = .milliseconds(500)
    private static let refreshInterval: Duration = .milliseconds(100)
    private static let fadeDuration: TimeInterval = 0.2
    /// 和其他提示之间的距离。
    private static let spacing: CGFloat = 8

    /// 显示在哪块屏幕、卡片底边到屏幕底边的距离（Sheet 打开时浮在 Sheet 上方），以及中线的横坐标
    /// （nil 时在屏幕正中；管理窗口中显示在窗口底部）。
    var placement: () -> (screen: NSScreen?, bottomInset: CGFloat, centerX: CGFloat?) = {
        (nil, ToastController.restingBottomInset(on: nil), nil)
    }

    private let model = Model()
    private let panel = FloatingPanel()
    private let hostingController: NSHostingController<ProgressToastView>
    private var refreshTask: Task<Void, Never>?

    init() {
        let model = model
        hostingController = NSHostingController(rootView: ProgressToastView(model: model, onCancel: { _ in }))
        // 窗口尺寸由这里按内容计算后设置，不让 SwiftUI 自动调整
        hostingController.sizingOptions = []
        hostingController.rootView = ProgressToastView(model: model) { [weak self] id in self?.cancel(id) }
        panel.contentViewController = hostingController
        // 点击「取消」时不成为 key window：Sheet 打开时，否则 Sheet 会失去 key 状态而收起
        panel.becomesKeyOnlyIfNeeded = true
    }

    /// 显示出来时占用的高度（含间距）：其他提示要放在它上面，不重叠。
    var occupiedHeight: CGFloat {
        guard !model.entries.isEmpty else { return 0 }
        return panel.frame.height - FloatingCard.shadowMargin * 2 + Self.spacing
    }

    /// 在后台执行 `work`，把 `Progress` 交给它记录进度、检查取消。超过半秒还没完成时显示进度；
    /// 用户点「取消」后 `work` 抛出 `CancellationError`。
    func run<T: Sendable>(
        _ title: LocalizedStringKey, systemImage: String, _ work: @escaping @Sendable (Progress) throws -> T
    ) async throws -> T {
        let progress = Progress()
        let id = UUID()
        let reveal = Task { [weak self] in
            try? await Task.sleep(for: Self.showDelay)
            guard !Task.isCancelled, let self else { return }
            self.add(
                Entry(
                    id: id, title: title, systemImage: systemImage, progress: progress,
                    fraction: progress.fractionCompleted))
        }
        defer {
            reveal.cancel()
            remove(id)
        }
        return try await Task.detached(priority: .userInitiated) { try work(progress) }.value
    }

    private func cancel(_ id: Entry.ID) {
        guard let index = model.entries.firstIndex(where: { $0.id == id }) else { return }
        model.entries[index].isCancelling = true
        model.entries[index].progress.cancel()
    }

    private func add(_ entry: Entry) {
        let wasEmpty = model.entries.isEmpty
        model.entries.append(entry)
        layout()
        guard wasEmpty else { return }
        panel.alphaValue = 0
        // 只显示，不成为 key window
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            panel.animator().alphaValue = 1
        }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.refreshInterval)
                self?.refresh()
            }
        }
    }

    private func remove(_ id: Entry.ID) {
        guard let index = model.entries.firstIndex(where: { $0.id == id }) else { return }
        model.entries.remove(at: index)
        guard model.entries.isEmpty else { return layout() }
        refreshTask?.cancel()
        refreshTask = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // 淡出期间又有新的操作显示出来时保留窗口
                guard let self, self.model.entries.isEmpty else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    private func refresh() {
        for index in model.entries.indices {
            let fraction = model.entries[index].progress.fractionCompleted
            if model.entries[index].fraction != fraction {
                model.entries[index].fraction = fraction
            }
        }
    }

    /// 按 `placement` 移到新的位置并放到最前面：Sheet 弹出或收起时跟着移动（D-57）。
    /// `animated` 为 true 时按当前 `NSAnimationContext` 的动画移过去。
    func move(animated: Bool) {
        guard !model.entries.isEmpty else { return }
        layout(animated: animated)
        // Sheet 弹出时排到了提示前面
        panel.orderFrontRegardless()
    }

    private func layout(animated: Bool = false) {
        let (screen, bottomInset, centerX) = placement()
        guard let screen = screen ?? NSScreen.withMouse else { return }
        // 不能用 NSHostingView.fittingSize：sizingOptions 为空时它不计算 SwiftUI 内容，会得到 0
        let size = hostingController.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        let frame = NSRect(
            x: (centerX ?? screen.frame.midX) - size.width / 2,
            // 窗口比卡片四周各大出一圈透明边距
            y: screen.frame.minY + bottomInset - FloatingCard.shadowMargin,
            width: size.width,
            height: size.height)
        if panel.frame != frame {
            (animated ? panel.animator() : panel).setFrame(frame, display: true)
        }
    }
}

/// 进度提示的内容：每个操作一行，标题、百分比、进度条和「取消」。
struct ProgressToastView: View {
    let model: ProgressToastController.Model
    let onCancel: (ProgressToastController.Entry.ID) -> Void

    var body: some View {
        VStack(spacing: 12) {
            ForEach(model.entries) { entry in
                HStack(spacing: 12) {
                    Image(systemName: entry.systemImage)
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(entry.title)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(entry.fraction, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: entry.fraction)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                    Button("Cancel") { onCancel(entry.id) }
                        .controlSize(.small)
                        .disabled(entry.isCancelling)
                }
            }
        }
        .frame(width: 340)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .floatingCard(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(FloatingCard.shadowMargin)
        .fixedSize()
    }
}
