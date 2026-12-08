import Foundation

/// 暂停剪贴板记录的选项（CB-12），菜单栏和 Sheet 的更多菜单共用。
enum ClipboardPauseOption: CaseIterable {
    case fiveMinutes, oneHour, untilResumed

    /// nil 表示直到手动恢复。
    var duration: Duration? {
        switch self {
        case .fiveMinutes: .seconds(5 * 60)
        case .oneHour: .seconds(60 * 60)
        case .untilResumed: nil
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .fiveMinutes: "Pause for 5 Minutes"
        case .oneHour: "Pause for 1 Hour"
        case .untilResumed: "Pause Until Resumed"
        }
    }
}
