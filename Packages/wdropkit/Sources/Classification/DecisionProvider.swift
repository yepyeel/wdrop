import Extraction
import Foundation

/// 分类服务（D-32）：TypeSafe Jev，或兼容 OpenAI Decisions API 的服务（OpenAI、Azure OpenAI）。
/// 两者都只输出结构化的判断结果，不生成文字；只在用户打开智能分类并配置好 API Key 后联网（D-13）。
public enum DecisionProvider: String, CaseIterable, Sendable {
    case typeSafe
    case openAI

    /// 官方地址（PRD-03 §10）。Azure OpenAI 填资源的地址：`https://<资源名>.openai.azure.com/openai/v1`。
    public var defaultBaseURL: URL {
        switch self {
        case .typeSafe: URL(string: "https://api.typesafe.ai")!
        case .openAI: URL(string: "https://api.openai.com/v1")!
        }
    }

    /// 服务的网页控制台，用来管理 API Key 和查看账单（JV-12）。由浏览器打开，App 不访问这个地址。
    public var consoleURL: URL {
        switch self {
        case .typeSafe: URL(string: "https://console.typesafe.ai")!
        case .openAI: URL(string: "https://platform.openai.com")!
        }
    }

    public var defaultModel: String {
        switch self {
        case .typeSafe: "jev-latest"
        case .openAI: "gpt-6-luna"
        }
    }

    /// 发送判断请求的地址。
    func decisionURL(base: URL) -> URL {
        switch self {
        case .typeSafe: base.appending(path: "v1/systemone")
        case .openAI: base.appending(path: "decisions")
        }
    }

    /// 列出可用模型的地址（JV-01）。
    func modelsURL(base: URL) -> URL {
        switch self {
        case .typeSafe: base.appending(path: "v1/models")
        case .openAI: base.appending(path: "models")
        }
    }
}

/// 分类服务的配置，来自设置（PRD-03 §10）。
public struct ClassifierConfiguration: Sendable, Equatable {
    public var provider: DecisionProvider
    public var apiKey: String
    public var model: String
    public var baseURL: URL
    /// 置信度不低于它时才写入分类（PRD-03 §5.4）。
    public var threshold: Double
    /// 正文摘录最多多少个字（PRD-03 §5.2）。文件的摘录在提取时最多 4,000 个字，设得更长对文件没有作用，
    /// 所以不超过这个上限，文字和文件一致。
    public var excerptLength: Int
    public var categories: [CategoryDefinition]

    public init(
        provider: DecisionProvider, apiKey: String, model: String? = nil, baseURL: URL? = nil,
        threshold: Double = 0.6, excerptLength: Int = 4_000, categories: [CategoryDefinition] = Categories.automatic
    ) {
        self.provider = provider
        self.apiKey = apiKey
        self.model = model.flatMap { $0.isEmpty ? nil : $0 } ?? provider.defaultModel
        self.baseURL = baseURL ?? provider.defaultBaseURL
        self.threshold = threshold
        self.excerptLength = min(excerptLength, TextExtractor.defaultLimit)
        self.categories = categories
    }
}
