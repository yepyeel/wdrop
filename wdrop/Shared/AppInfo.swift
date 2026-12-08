import Foundation

/// 从 Info.plist 读取的 App 信息。
enum AppInfo {
    static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.yepyeel.wdrop"
    static let name = string(for: "CFBundleDisplayName") ?? ProcessInfo.processInfo.processName
    static let version = string(for: "CFBundleShortVersionString") ?? ""
    static let build = string(for: "CFBundleVersion") ?? ""

    // UP-08：同版本首次构建不显示后缀；内部 build 只用于更新比较。
    static let revision = max(0, Int(string(for: "WdropBuildRevision") ?? "") ?? 0)

    private static func string(for key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}
