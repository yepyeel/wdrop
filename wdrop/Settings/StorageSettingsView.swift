import Core
import SwiftUI

/// 设置 → 暂存与库（PRD-02 §13）。改动立即生效（见 `AppServices`）。Sheet 的拖拽行为在「Sheet」页中。
/// 存储空间页面（ST-53）是设置中的下一页，这里可以直接过去（D-61）；库的存放位置（ST-54）随对应的功能加入。
struct StorageSettingsView: View {
    /// 打开侧边栏中的存储空间页面。
    let onShowStorageUsage: () -> Void

    @AppStorage(Preferences.Key.shelfRemovesDraggedItems) private var shelfRemovesDraggedItems = true
    @AppStorage(Preferences.Key.shelfIdleDays) private var shelfIdleDays = 3
    @AppStorage(Preferences.Key.pinConvertsReferences) private var pinConvertsReferences = true
    @AppStorage(Preferences.Key.largeFileThresholdMB) private var largeFileThresholdMB = 1_024
    @AppStorage(Preferences.Key.recentlyDeletedDays) private var recentlyDeletedDays = 30
    @AppStorage(Preferences.Key.hasExplainedCut) private var hasExplainedCut = false

    var body: some View {
        SettingsForm(.shelfAndLibrary) {
            SettingsSection("Shelf") {
                SettingsToggle(
                    "Remove items after dragging them out", icon: "arrow.up.forward.square",
                    isOn: $shelfRemovesDraggedItems)
                SettingsPicker("Clean up idle items after", icon: "timer", selection: $shelfIdleDays) {
                    Text("1 Day").tag(1)
                    Text("3 Days").tag(3)
                    Text("7 Days").tag(7)
                    Text("Never").tag(0)
                }
            }

            SettingsSection("Library") {
                SettingsToggle(
                    "Convert references to copies when pinning",
                    description: "A copy keeps the item even if the original file is deleted.",
                    icon: "doc.on.doc", isOn: $pinConvertsReferences)
                SettingsPicker(
                    "Ask before copying files larger than",
                    description: "wdrop only asks when it can't clone the file, such as when it's on another disk.",
                    icon: "questionmark.app", selection: $largeFileThresholdMB
                ) {
                    Text(verbatim: "500 MB").tag(500)
                    Text(verbatim: "1 GB").tag(1_024)
                    Text(verbatim: "5 GB").tag(5_120)
                    Text(verbatim: "10 GB").tag(10_240)
                }
                SettingsPicker("Keep recently deleted items for", icon: "trash", selection: $recentlyDeletedDays) {
                    Text("7 Days").tag(7)
                    Text("30 Days").tag(30)
                    Text("90 Days").tag(90)
                }
            }

            SettingsSection {
                SettingsRow(title: Text(SettingsPage.storage.title), icon: "internaldrive") {
                    Button("Show Storage", action: onShowStorageUsage)
                }
                SettingsRow(
                    "Explanation before the first cut",
                    description: "Explains that cut files move into the library and can be put back at any time.",
                    icon: "scissors"
                ) {
                    Button("Show Again") { hasExplainedCut = false }
                        .disabled(!hasExplainedCut)
                }
            }
        }
    }
}
