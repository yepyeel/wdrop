import Foundation

/// 敏感内容识别（CB-15）：银行卡号、常见的密钥格式、JWT、PEM 私钥。识别到的剪贴板条目打码显示、
/// 不发送给分类服务，并按设置自动删除。
///
/// 宁可漏掉少数格式，也不把普通文字误判为敏感：误判的条目会被自动删除。用户可以在右键菜单中改标记（D-36）。
public enum SensitiveContent {
    /// 最多检查开头的这么多字：和全文索引保留的文字一样长（`ClipboardEntry.maximumSearchTextLength`）。
    static let maximumLength = 100_000

    public static func contains(in text: String) -> Bool {
        let text = String(text.prefix(maximumLength))
        let range = NSRange(text.startIndex..., in: text)
        if patterns.contains(where: { $0.firstMatch(in: text, range: range) != nil }) {
            return true
        }
        return cardNumber.matches(in: text, range: range).contains { match in
            Range(match.range, in: text).map { isCardNumber(text[$0].filter(\.isNumber)) } ?? false
        }
    }

    /// 前后不能紧挨着字母、数字等，避免从一长串字符中间截出一段。
    private static let boundary = "(?<![A-Za-z0-9_-])"

    private static let patterns: [NSRegularExpression] = [
        // PEM 私钥，包括 RSA、EC、OpenSSH、加密的私钥和 PGP 私钥
        #"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----"#,
        // OpenAI、Anthropic 等：sk-…
        boundary + #"sk-[A-Za-z0-9_-]{20,}"#,
        // Stripe
        boundary + #"[rs]k_(?:live|test)_[A-Za-z0-9]{16,}"#,
        // GitHub
        boundary + #"gh[pousr]_[A-Za-z0-9]{36,}"#,
        boundary + #"github_pat_[A-Za-z0-9_]{22,}"#,
        // GitLab
        boundary + #"glpat-[A-Za-z0-9_-]{20,}"#,
        // AWS 访问密钥
        boundary + #"(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#,
        // Slack
        boundary + #"xox[abprs]-[A-Za-z0-9-]{10,}"#,
        // Google API Key
        boundary + #"AIza[A-Za-z0-9_-]{35}(?![A-Za-z0-9_-])"#,
        // JWT：头部和载荷都是以 {" 开头的 JSON，Base64URL 编码后以 eyJ 开头
        boundary + #"eyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// 13–19 位数字，数字之间可以有一个空格或连字符。
    private static let cardNumber = try! NSRegularExpression(pattern: #"(?<![0-9])[0-9](?:[ -]?[0-9]){12,18}(?![0-9])"#)

    /// 常见卡组织的号段（3 开头的美国运通、JCB、大来，4 开头的 Visa，5 开头的万事达，6 开头的银联、Discover），
    /// 再用 Luhn 校验。13 位的毫秒时间戳以 1 开头，不会被当成卡号。
    static func isCardNumber(_ digits: String) -> Bool {
        guard (13...19).contains(digits.count), let first = digits.first, ("3"..."6").contains(first) else {
            return false
        }
        var sum = 0
        for (index, character) in digits.reversed().enumerated() {
            guard var digit = character.wholeNumberValue else { return false }
            if index % 2 == 1 {
                digit *= 2
                if digit > 9 { digit -= 9 }
            }
            sum += digit
        }
        return sum % 10 == 0
    }
}
