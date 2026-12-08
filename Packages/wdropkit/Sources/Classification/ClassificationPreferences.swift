import Core
import Foundation

/// D-32、JV-01：每个分类服务单独保存模型和地址，切换时不会丢失或串用配置。
/// API Key 仍由 APIKeyStore 保存到钥匙串，不写进这里。
public struct ClassificationPreferences {
    public struct Settings: Equatable {
        public var model: String
        public var baseURL: String

        public init(model: String = "", baseURL: String = "") {
            self.model = model
            self.baseURL = baseURL
        }
    }

    private let defaults: UserDefaults
    private static let migrationKey = "classification.hasMigratedServiceSettings"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // 旧版本的共用配置只属于当时选中的服务，迁移一次；不覆盖已经独立保存的配置。
        if !defaults.bool(forKey: Self.migrationKey) {
            let selected =
                DecisionProvider(rawValue: defaults.string(forKey: Preferences.Key.classificationProvider) ?? "")
                ?? .typeSafe
            if defaults.dictionary(forKey: Self.key(for: selected)) == nil {
                save(
                    Settings(
                        model: defaults.string(forKey: Preferences.Key.classificationModel) ?? "",
                        baseURL: defaults.string(forKey: Preferences.Key.classificationBaseURL) ?? ""),
                    for: selected)
            }
            defaults.set(true, forKey: Self.migrationKey)
        }
    }

    public func settings(for provider: DecisionProvider) -> Settings {
        let stored = defaults.dictionary(forKey: Self.key(for: provider))
        return Settings(model: stored?["model"] as? String ?? "", baseURL: stored?["baseURL"] as? String ?? "")
    }

    public func save(_ settings: Settings, for provider: DecisionProvider) {
        // 一次写入模型与地址，配置观察者不会读到两次写入之间的组合。
        defaults.set(["model": settings.model, "baseURL": settings.baseURL], forKey: Self.key(for: provider))
    }

    /// JV-09、D-81：未设置过时暂存和库开启、剪贴板关闭，不依赖调用方先注册默认值。
    public var zones: Set<Zone> {
        Set(
            Zone.allCases.filter { zone in
                defaults.object(forKey: Self.scopeKey(zone)) == nil
                    ? zone != .clipboard : defaults.bool(forKey: Self.scopeKey(zone))
            })
    }

    /// JV-09：重新开启过的区域只自动分类开启之后放进来的条目；没有记录的区域只受总开关的开启时间限制。
    public var zoneSince: [Zone: Date] {
        Zone.allCases.reduce(into: [:]) { result, zone in
            let since = defaults.double(forKey: Self.sinceKey(zone))
            if since > 0 { result[zone] = Date(timeIntervalSince1970: since) }
        }
    }

    public static func scopeKey(_ zone: Zone) -> String {
        switch zone {
        case .clipboard: Preferences.Key.classificationClipboard
        case .shelf: Preferences.Key.classificationShelf
        case .library: Preferences.Key.classificationLibrary
        }
    }

    /// D-46：入队前在主线程取下，写入事务中再核对。关闭前还没写进数据库的后台入队，不能在撤回之后生效。
    public static func requestEpoch(in defaults: UserDefaults = .standard) -> Int {
        defaults.integer(forKey: Preferences.Key.classificationRequestEpoch)
    }

    /// 关闭总开关、分类范围或清除自动分类时，在撤回数据库中的请求之前调用。
    public static func invalidateQueuedRequests(in defaults: UserDefaults = .standard) {
        defaults.set(requestEpoch(in: defaults) + 1, forKey: Preferences.Key.classificationRequestEpoch)
    }

    public static func sinceKey(_ zone: Zone) -> String {
        switch zone {
        case .clipboard: Preferences.Key.classificationClipboardSince
        case .shelf: Preferences.Key.classificationShelfSince
        case .library: Preferences.Key.classificationLibrarySince
        }
    }

    private static func key(for provider: DecisionProvider) -> String {
        "classification.serviceSettings.\(provider.rawValue)"
    }
}
