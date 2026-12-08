import Core
import Foundation

/// JV-11、D-48：用量统计只针对 TypeSafe Jev。OpenAI Decisions API 没有公开价格，不统计也不显示用量。
extension DecisionProvider {
    public var tracksUsage: Bool { inputPricePerMillionTokens != nil }

    /// 每百万输入 tokens 的价格（美元），输出免费（PRD-03 §3）。
    public var inputPricePerMillionTokens: Decimal? {
        switch self {
        case .typeSafe: Decimal(string: "0.042")
        case .openAI: nil
        }
    }

    /// 按服务报告的输入 tokens 估算的费用（美元）；没有返回用量的请求不计入。实际费用以服务商的账单为准。
    public func estimatedCost(of usage: ClassificationUsage) -> Decimal? {
        inputPricePerMillionTokens.map { Decimal(usage.inputTokens) * $0 / 1_000_000 }
    }
}

extension AppDatabase {
    /// JV-11：记下一次成功请求的用量。不统计的服务直接跳过。
    public func recordUsage(of decision: Decision, provider: DecisionProvider, at date: Date = .now) throws {
        guard provider.tracksUsage else { return }
        try recordClassificationUsage(provider: provider.rawValue, inputTokens: decision.inputTokens, at: date)
    }
}
