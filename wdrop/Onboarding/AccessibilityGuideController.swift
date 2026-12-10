import AppKit
import Capture
import SwiftUI

/// 拖拽授权（OB-02、D-71）：打开系统设置的权限页，在窗口下方放一张卡片，用户把上面的 wdrop 图标拖进列表。
///
/// 不调用 `AutoPaste.requestAccessibility()`：系统的询问框会盖在系统设置上，还会先把 wdrop 以关闭状态加进列表。
/// 系统设置的位置用窗口服务器的边界读取，不需要屏幕录制权限。
final class AccessibilityGuideController {
    enum Outcome {
        case granted
        case cancelled
    }

    /// macOS 27 把「隐私与安全性」中的「辅助功能」改名了（2026-11-04 在 27.2 的系统设置资源中核对）。
    static var settingsPaneName: String {
        if #available(macOS 27, *) {
            String(localized: "Device Control and Data Access")
        } else {
            String(localized: "Accessibility")
        }
    }

    private static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    private static let settingsBundleIdentifier = "com.apple.systempreferences"
    /// 卡片跟着窗口移动的间隔。
    private static let tickInterval: Duration = .milliseconds(50)
    /// 每隔多少次检查一次权限：约 0.5 s，用户开启后 `AXIsProcessTrusted()` 立即生效。
    private static let ticksPerTrustCheck = 10
    /// 等系统设置启动的最长时间，超过后结束引导，用户不会停在什么都看不到的状态。
    private static let launchTimeout: Duration = .seconds(10)
    /// 授权成功后卡片上的提示停留多久。
    private static let grantedDuration: Duration = .seconds(1.2)
    /// 比系统设置窗口小的是它的辅助窗口，不跟着它们。
    private static let minimumWindowSize = CGSize(width: 320, height: 240)

    let panel = FloatingPanel()
    private let hostingController = NSHostingController(rootView: AnyView(EmptyView()))
    private let card = GuideCardModel()
    private var isCardMounted = false
    private var task: Task<Void, Never>?
    private var onFinish: ((Outcome) -> Void)?

    /// 调试命令换成假的状态，不用改动系统权限就能走完流程。
    var isTrusted: () -> Bool = { AutoPaste.isAccessibilityTrusted }

    init() {
        // 窗口尺寸由这里按内容计算后设置，不让 SwiftUI 自动调整
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        // 点击关闭按钮和拖动图标时不成为 key window，系统设置留在前台
        panel.becomesKeyOnlyIfNeeded = true
    }

    /// 打开权限页并显示卡片。引导已经在进行时只把权限页重新打开，结果仍然交给最初的调用方。
    func start(onFinish: ((Outcome) -> Void)? = nil) {
        NSWorkspace.shared.open(Self.settingsURL)
        guard task == nil else { return }
        self.onFinish = onFinish
        card.isGranted = false
        task = Task { [weak self] in await self?.run() }
    }

    func cancel() {
        task?.cancel()
        finish(.cancelled)
    }

    private func run() async {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.launchTimeout
        var hasLaunched = false
        var tick = 0
        while !Task.isCancelled {
            if tick.isMultiple(of: Self.ticksPerTrustCheck), isTrusted() {
                await showGranted()
                return
            }
            tick += 1
            follow(frontSettingsWindow())
            if settingsApp != nil {
                hasLaunched = true
            } else if hasLaunched || clock.now > deadline {
                finish(.cancelled)
                return
            }
            try? await Task.sleep(for: Self.tickInterval)
        }
    }

    private func showGranted() async {
        card.isGranted = true
        if panel.isVisible {
            try? await Task.sleep(for: Self.grantedDuration)
        }
        guard !Task.isCancelled else { return }
        finish(.granted)
    }

    private func finish(_ outcome: Outcome) {
        task = nil
        hideCard()
        let onFinish = onFinish
        self.onFinish = nil
        onFinish?(outcome)
    }

    private var settingsApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.settingsBundleIdentifier).first
    }

    /// 系统设置在前台时，它的主窗口（AppKit 坐标）。
    private func frontSettingsWindow() -> CGRect? {
        guard let app = settingsApp, app.isActive, let primaryScreen = NSScreen.screens.first,
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }
        let frames = windows.compactMap { window -> CGRect? in
            guard window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                window[kCGWindowLayer as String] as? Int == 0,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds),
                frame.width >= Self.minimumWindowSize.width, frame.height >= Self.minimumWindowSize.height
            else { return nil }
            return frame
        }
        return frames.max { $0.width * $0.height < $1.width * $1.height }.map {
            PermissionGuidePlacement.appKitFrame(fromWindowServer: $0, primaryScreenHeight: primaryScreen.frame.height)
        }
    }

    /// 把卡片放到系统设置的窗口下方。用户切到了其他 App 时没有窗口：卡片不留在别人的窗口上，切回来时再显示。
    /// 回归测试直接调用，不用打开系统设置。
    func follow(_ window: CGRect?) {
        if let window {
            place(below: window)
        } else {
            hideCard()
        }
    }

    private func place(below window: CGRect) {
        setCardMounted(true)
        let margin = FloatingCard.shadowMargin
        // 不能用 NSHostingView.fittingSize：sizingOptions 为空时它不计算 SwiftUI 内容，会得到 0
        let size = hostingController.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        let center = CGPoint(x: window.midX, y: window.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
        let cardFrame = PermissionGuidePlacement.cardFrame(
            size: CGSize(width: size.width - margin * 2, height: size.height - margin * 2),
            below: window, in: screen?.visibleFrame ?? window)
        // 窗口比卡片四周各大出一圈透明边距
        let frame = cardFrame.insetBy(dx: -margin, dy: -margin)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func hideCard() {
        panel.orderOut(nil)
        setCardMounted(false)
    }

    /// 卡片只在显示期间留在视图树里（Issue #13）：macOS 26 起，箭头的循环动画在窗口隐藏后仍然逐帧刷新，一直占用 CPU。
    private func setCardMounted(_ mounted: Bool) {
        guard mounted != isCardMounted else { return }
        isCardMounted = mounted
        hostingController.rootView =
            mounted
            ? AnyView(GuideCard(model: card) { [weak self] in self?.cancel() })
            : AnyView(EmptyView())
    }
}

@Observable
private final class GuideCardModel {
    var isGranted = false
}

/// 系统设置窗口下方的卡片：可拖的图标和说明；授权后换成成功提示，尺寸不变。
private struct GuideCard: View {
    let model: GuideCardModel
    let onClose: () -> Void

    var body: some View {
        ZStack {
            instructions
                .opacity(model.isGranted ? 0 : 1)
                .allowsHitTesting(!model.isGranted)
            if model.isGranted {
                Label("Automatic paste is on", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
            }
        }
        .padding(14)
        .frame(width: 350)
        .floatingCard(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(FloatingCard.shadowMargin)
    }

    private var instructions: some View {
        HStack(spacing: 14) {
            AppIconDragSource()
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text("Drag wdrop into the list above")
                } icon: {
                    GuideArrow()
                }
                .font(.headline)
                Text("If it's listed, turn on its switch.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help(Text("Close"))
            .accessibilityLabel(Text("Close"))
        }
    }
}

/// 卡片上指向系统设置列表的箭头。「减弱动态效果」打开时保持静止。
private struct GuideArrow: View {
    /// macOS 14、15 每隔这么久跳一下，和 macOS 26 的周期动画节奏相近。
    private static let interval: Duration = .seconds(2)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounces = 0

    var body: some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            Image(systemName: "arrow.up")
                .symbolEffect(.wiggle.up, options: .repeat(.periodic(delay: 1.5)), isActive: !reduceMotion)
        } else {
            // D-107：macOS 14、15 没有 wiggle 和周期重复，按固定间隔触发一次 bounce。
            Image(systemName: "arrow.up")
                .symbolEffect(.bounce.up, value: bounces)
                .task(id: reduceMotion) {
                    guard !reduceMotion else { return }
                    while true {
                        do {
                            try await Task.sleep(for: Self.interval)
                        } catch {
                            return
                        }
                        bounces &+= 1
                    }
                }
        }
    }
}
