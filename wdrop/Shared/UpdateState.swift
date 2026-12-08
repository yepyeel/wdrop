import CoreGraphics
import Observation

/// 界面看到的软件更新状态（PRD-00 §13.1）。Sparkle 只在 `UpdateController` 中使用，
/// 所以回归测试编译界面代码时不用链接它。
@Observable
final class UpdateState {
    /// UP-03：菜单项右上角的红色角标。系统菜单不显示这一项的图片（SwiftUI 的 Label 和 `NSMenuItem.image` 都试过），
    /// 系统自带的 badge 只有灰色，所以用缩小并上移的彩色文字。
    static let badge = "●"
    static let badgeFontSize: CGFloat = 7
    static let badgeBaselineOffset: CGFloat = 6

    /// UP-03：发现了新版本，用户还没有安装或跳过。Sheet 的更多按钮显示红点，两个菜单中出现带红点的「更新版本」。
    /// 只保存在内存中，App 重启后由下一次定时检查恢复。
    var isUpdateAvailable = false
    /// 更新程序没有启动，或者正在后台下载时不能检查。
    var canCheckForUpdates = false
    /// UP-02：默认自动检查，用户可在设置中关闭；启动时从 Sparkle 同步已保存的选择。
    var automaticallyChecks = true {
        didSet { onAutomaticallyChecksChange(automaticallyChecks) }
    }

    @ObservationIgnored var onAutomaticallyChecksChange: (Bool) -> Void = { _ in }
    /// 手动检查更新；已经发现新版本时把更新窗口带到前面（UP-02、UP-03）。
    @ObservationIgnored var showUpdate: () -> Void = {}
}
