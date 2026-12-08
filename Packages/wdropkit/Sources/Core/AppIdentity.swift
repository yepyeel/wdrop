import Foundation

/// 当前这份构建的身份（D-69）。正式版、测试版和开发版的 Bundle ID 和产品名都不同，所以设置、系统权限、钥匙串和
/// 数据目录互相独立。身份由工程的构建配置决定，这里只读取；代码中不要写死正式版的值，否则调试时会碰到正式版的数据。
public enum AppIdentity {
    /// 正式版的 Bundle ID（D-21）。
    public static let productionBundleID = "com.yepyeel.wdrop"

    /// 当前构建的 Bundle ID。命令行工具和探针脚本没有 Bundle ID，按正式版处理。
    public static let bundleID = Bundle.main.bundleIdentifier ?? productionBundleID

    /// 测试版和开发版的 Bundle ID 比正式版多出的后缀，和工程的构建配置一致。
    private static let variantSuffixes = [".beta", ".dev"]

    /// 两个 Bundle ID 是否属于同一个产品的不同构建。
    public static func isSameProduct(_ first: String, _ second: String) -> Bool {
        productID(of: first) == productID(of: second)
    }

    private static func productID(of bundleID: String) -> String {
        for suffix in variantSuffixes where bundleID.hasSuffix(suffix) {
            return String(bundleID.dropLast(suffix.count))
        }
        return bundleID
    }
}
