import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// 自动粘贴（CB-21）：内容写入剪贴板后，向前台 App 发送 ⌘V。
///
/// 收起 Sheet 由界面层负责。必须等 Sheet 交出键盘焦点、前台 App 的窗口重新成为 key window 之后，
/// 再调用 `currentDecision()` 和 `sendPasteKeystroke(to:)`，不用等 Sheet 滑完（D-68）：
/// 否则前台 App 的光标还没有恢复，⌘V 可能落空。
public enum AutoPaste {
    /// 回车粘贴时怎么做（PRD-04 §5 第 3–5 步）。
    public enum Decision: Sendable, Equatable {
        /// 直接发送 ⌘V。
        case paste
        /// 处于安全输入状态（如密码框获得了焦点）：先请用户确认再粘贴（D-23）。
        case confirmFirst
        /// 没有辅助功能权限，不能发送 ⌘V：只复制。
        case copyOnly
    }

    /// 没有权限时确认了也粘贴不了，所以先判断权限。
    public static func decide(isAccessibilityTrusted: Bool, isSecureInputEnabled: Bool) -> Decision {
        if !isAccessibilityTrusted {
            return .copyOnly
        }
        if isSecureInputEnabled {
            return .confirmFirst
        }
        return .paste
    }

    /// 按当前的系统状态决定。
    public static func currentDecision() -> Decision {
        decide(isAccessibilityTrusted: isAccessibilityTrusted, isSecureInputEnabled: isSecureInputEnabled)
    }

    public static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// 任何 App 开启了安全输入（密码框获得焦点、终端的「安全键盘输入」）时为 true。
    public static var isSecureInputEnabled: Bool {
        IsSecureEventInputEnabled()
    }

    /// 请求辅助功能权限。还没有询问过时，系统会弹出提示，引导用户去系统设置中开启。
    public static func requestAccessibility() {
        // kAXTrustedCheckOptionPrompt 的值。直接写字符串，避免在 Swift 6 中引用全局可变变量
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// 向这次粘贴开始时记录的目标 App 发送 ⌘V（CB-21）。
    /// 调用方仍需确认目标 App 没有切换、Sheet 已交出键盘焦点；指定进程也避免检查后瞬间切换 App 时误发。
    ///
    /// 使用 V 键在 ANSI 键盘上的位置（kVK_ANSI_V）。Dvorak 等键盘布局下，这个位置可能是其他字母，之后再处理。
    public static func sendPasteKeystroke(to processIdentifier: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyCode = CGKeyCode(kVK_ANSI_V)
        for isKeyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isKeyDown)
            // 只带 ⌘：用户此时按着的其他修饰键（如 ⇧）不能混进来
            event?.flags = .maskCommand
            event?.postToPid(processIdentifier)
        }
    }
}
