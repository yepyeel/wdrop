import AppKit
import OSLog
import ServiceManagement
import SwiftUI

/// 设置 → 通用（PRD-00 §7）：开机启动、菜单栏图标、版本和软件更新（SH-10、D-61、D-65）。
struct GeneralSettingsView: View {
    @Bindable var updates: UpdateState
    @Bindable var statusItem: StatusItemController
    /// 开机启动的状态以系统的登录项为准，不另存设置（D-60）：用户可能在系统设置中改过，
    /// 所以每次显示和回到 wdrop 时重新读取。
    @State private var loginItemStatus = SMAppService.mainApp.status
    @State private var loginItemFailed = false

    private static let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Settings")

    var body: some View {
        SettingsForm(.general) {
            SettingsSection {
                SettingsToggle("Open at login", icon: "power", isOn: opensAtLoginBinding)
                if loginItemFailed {
                    Text("Couldn't change this setting. Try again.").foregroundStyle(.red)
                }
                SettingsToggle("Show icon in menu bar", icon: "menubar.rectangle", isOn: $statusItem.isVisible)
            } footer: {
                // 已经登记，但要用户在系统设置中允许（比如在那里关掉过）
                if loginItemStatus == .requiresApproval {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("To open wdrop at login, allow it in System Settings → General → Login Items.")
                        Button("Open Login Items Settings") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }
            }

            SettingsSection("About") {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: AppInfo.name)
                            .font(.system(size: 14, weight: .semibold))
                        Group {
                            if AppInfo.revision == 0 {
                                Text("Version \(AppInfo.version)")
                            } else {
                                Text("Version \(AppInfo.version) (\(String(AppInfo.revision)))")
                            }
                        }
                        .settingsDescription()
                        .textSelection(.enabled)
                    }
                    Spacer(minLength: 12)
                    Button("Check for Updates") { updates.showUpdate() }
                        .disabled(!updates.canCheckForUpdates)
                }
                // UP-02、D-13：默认自动检查，用户可在这里关闭
                SettingsToggle(
                    "Check for updates automatically", icon: "arrow.triangle.2.circlepath",
                    isOn: $updates.automaticallyChecks)
            }
        }
        .onAppear(perform: reloadLoginItemStatus)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reloadLoginItemStatus()
        }
    }

    private var opensAtLoginBinding: Binding<Bool> {
        Binding {
            loginItemStatus == .enabled || loginItemStatus == .requiresApproval
        } set: { isOn in
            setOpensAtLogin(isOn)
        }
    }

    private func setOpensAtLogin(_ isOn: Bool) {
        do {
            if isOn {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemFailed = false
        } catch {
            Self.logger.error("change login item failed: \(error.localizedDescription, privacy: .public)")
            // 被系统设置拦下时，状态会变成「需要允许」，由下面的说明引导用户，不算失败
            loginItemFailed = SMAppService.mainApp.status != .requiresApproval
        }
        reloadLoginItemStatus()
    }

    private func reloadLoginItemStatus() {
        loginItemStatus = SMAppService.mainApp.status
    }
}
