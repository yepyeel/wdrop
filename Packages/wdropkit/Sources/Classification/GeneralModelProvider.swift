import Core
import Foundation

/// 通用模型服务（JV-13、D-85）：生成类目候选用。决策模型只能从给定的选项里选，建不了类目（D-82）。
/// 只有用户在设置中点击并确认后才发送请求（D-13）。
public enum GeneralModelProvider: String, CaseIterable, Sendable {
    case anthropic
    /// OpenAI，或兼容 Chat Completions 的服务：在服务地址中填它们自己的地址。
    case openAI

    public var defaultBaseURL: URL {
        switch self {
        case .anthropic: URL(string: "https://api.anthropic.com/v1")!
        case .openAI: URL(string: "https://api.openai.com/v1")!
        }
    }

    /// 没有填模型时用的模型。OpenAI 兼容的服务各有各的模型，要用户自己选。
    public var defaultModel: String {
        switch self {
        case .anthropic: "claude-opus-5-5"
        case .openAI: ""
        }
    }

    /// 钥匙串中的账号。和分类服务的 API Key 分开保存：填了别的兼容服务时不会覆盖 OpenAI Decisions API 的 Key。
    var keychainAccount: String { "generalModel.\(rawValue)" }
}

/// 通用模型的配置，来自设置。
public struct GeneralModelConfiguration: Sendable, Equatable {
    public var provider: GeneralModelProvider
    public var apiKey: String
    public var model: String
    public var baseURL: URL

    public init(provider: GeneralModelProvider, apiKey: String, model: String? = nil, baseURL: URL? = nil) {
        self.provider = provider
        self.apiKey = apiKey
        self.model = model.flatMap { $0.isEmpty ? nil : $0 } ?? provider.defaultModel
        self.baseURL = baseURL ?? provider.defaultBaseURL
    }
}

/// 每个通用模型服务单独保存模型和地址，切换时不会丢失或串用配置。API Key 由 APIKeyStore 保存到钥匙串。
public struct GeneralModelPreferences {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var provider: GeneralModelProvider {
        GeneralModelProvider(rawValue: defaults.string(forKey: Preferences.Key.generalModelProvider) ?? "")
            ?? .anthropic
    }

    public func settings(for provider: GeneralModelProvider) -> ClassificationPreferences.Settings {
        let stored = defaults.dictionary(forKey: Self.key(for: provider))
        return .init(model: stored?["model"] as? String ?? "", baseURL: stored?["baseURL"] as? String ?? "")
    }

    public func save(_ settings: ClassificationPreferences.Settings, for provider: GeneralModelProvider) {
        defaults.set(["model": settings.model, "baseURL": settings.baseURL], forKey: Self.key(for: provider))
    }

    /// 设置中的配置。没有 API Key，或这个服务没有默认模型又没选模型时为 nil。
    public func configuration(
        provider: GeneralModelProvider? = nil, keyStore: APIKeyStore = APIKeyStore()
    ) -> GeneralModelConfiguration? {
        let provider = provider ?? self.provider
        guard let key = keyStore.key(forGeneralModel: provider), !key.isEmpty else { return nil }
        let settings = settings(for: provider)
        let configuration = GeneralModelConfiguration(
            provider: provider, apiKey: key, model: settings.model,
            baseURL: settings.baseURL.isEmpty ? nil : URL(string: settings.baseURL))
        return configuration.model.isEmpty ? nil : configuration
    }

    private static func key(for provider: GeneralModelProvider) -> String {
        "generalModel.serviceSettings.\(provider.rawValue)"
    }
}
