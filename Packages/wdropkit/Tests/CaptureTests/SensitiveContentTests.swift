import Core
import Foundation
import Testing

@testable import Capture

/// 敏感内容识别（CB-15）。
struct SensitiveContentTests {
    @Test(arguments: [
        "4111 1111 1111 1111",
        "卡号：6222-0212-3456-7894，有效期 12/28",
        "5500005555555559",
        "378282246310005",
    ])
    func detectsCardNumbersThatPassLuhn(_ text: String) {
        #expect(SensitiveContent.contains(in: text))
    }

    @Test(arguments: [
        // Luhn 校验不通过
        "4111 1111 1111 1112",
        // 毫秒时间戳、订单号的号段不是卡组织的号段
        "1793000000123",
        "订单号 2026103012345678",
        // 位数不够或太多
        "4111 1111 1111",
        "41111111111111111111111",
        "电话 138 0013 8000",
    ])
    func ignoresOtherNumbers(_ text: String) {
        #expect(!SensitiveContent.contains(in: text))
    }

    @Test(arguments: [
        "OPENAI_API_KEY=sk-proj-AbCdEfGhIjKlMnOpQrStUvWx",
        "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx",
        "token: ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
        "github_pat_11ABCDEFG0123456789_abcdefghij",
        "aws_access_key_id = AKIAIOSFODNN7EXAMPLE",
        "sk_live_AbCdEfGhIjKlMnOp",
        "xoxb-1234567890-abcdefghij",
        "AIzaSyA-AbCdEfGhIjKlMnOpQrStUvWxYz01234",
        "glpat-AbCdEfGhIjKlMnOpQrSt",
        "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----",
        "-----BEGIN PRIVATE KEY-----",
        "-----BEGIN PGP PRIVATE KEY BLOCK-----",
    ])
    func detectsSecrets(_ text: String) {
        #expect(SensitiveContent.contains(in: text))
    }

    @Test(arguments: [
        "ask-me-anything-about-this-project",
        "risk-assessment-template-2026-final",
        "-----BEGIN PUBLIC KEY-----",
        "-----BEGIN CERTIFICATE-----",
        "AKIA 是一个前缀",
        "eyJ 开头的文字",
        "普通的一段话，没有任何密钥。",
    ])
    func ignoresOrdinaryText(_ text: String) {
        #expect(!SensitiveContent.contains(in: text))
    }

    @Test func clipboardEntryMarksSensitiveText() throws {
        func entry(_ text: String) -> ClipboardEntry? {
            ClipboardEntry(
                ClipboardSnapshot(
                    formats: [.init(itemIndex: 0, type: "public.utf8-plain-text", data: Data(text.utf8))],
                    sourceApp: "com.apple.Notes", sourceAppName: "备忘录"))
        }
        #expect(try #require(entry("卡号 4111111111111111")).item.isSensitive)
        #expect(try #require(entry("https://example.com/cb?token=sk-AbCdEfGhIjKlMnOpQrStUvWx")).item.isSensitive)
        #expect(try #require(entry("今天的会议纪要")).item.isSensitive == false)
    }

    /// CB-15：UTF-8 状态机在前后边界、组合字符、贪心回溯卡号、100k 截断及全部密钥变体上与原正则 100% 等价。
    @Test func stateMachineMatchesRegexEdgeCases() throws {
        let boundary = "(?<![A-Za-z0-9_-])"
        let referencePatterns: [NSRegularExpression] = try [
            #"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----"#,
            boundary + #"sk-[A-Za-z0-9_-]{20,}"#,
            boundary + #"[rs]k_(?:live|test)_[A-Za-z0-9]{16,}"#,
            boundary + #"gh[pousr]_[A-Za-z0-9]{36,}"#,
            boundary + #"github_pat_[A-Za-z0-9_]{22,}"#,
            boundary + #"glpat-[A-Za-z0-9_-]{20,}"#,
            boundary + #"(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#,
            boundary + #"xox[abprs]-[A-Za-z0-9-]{10,}"#,
            boundary + #"AIza[A-Za-z0-9_-]{35}(?![A-Za-z0-9_-])"#,
            boundary + #"eyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*"#,
        ].map { try NSRegularExpression(pattern: $0) }
        let referenceCard = try NSRegularExpression(pattern: #"(?<![0-9])[0-9](?:[ -]?[0-9]){12,18}(?![0-9])"#)

        func referenceContains(_ raw: String) -> Bool {
            let text = String(raw.prefix(100_000))
            let range = NSRange(text.startIndex..., in: text)
            if referencePatterns.contains(where: { $0.firstMatch(in: text, range: range) != nil }) { return true }
            return referenceCard.matches(in: text, range: range).contains { match in
                guard let r = Range(match.range, in: text) else { return false }
                let digits = text[r].filter(\.isNumber)
                guard (13...19).contains(digits.count), let first = digits.first, ("3"..."6").contains(first) else {
                    return false
                }
                var sum = 0
                for (index, ch) in digits.reversed().enumerated() {
                    guard var d = ch.wholeNumberValue else { return false }
                    if index % 2 == 1 {
                        d *= 2
                        if d > 9 { d -= 9 }
                    }
                    sum += d
                }
                return sum % 10 == 0
            }
        }

        let cases: [String] = [
            // 重叠/相邻卡号贪心回溯边界
            "4111-1111-1111-1111",
            "1234 4111 1111 1111 1111",
            "12345678901234567890-4111-1111-1111-1111",
            "1234-5678-9012-3456 4111-1111-1111-1111",
            "4111--1111-1111-1111",
            "04111-1111-1111-1111",
            // 负向前后断言与 Unicode 组合字符边界
            "prefix_sk-1234567890123456789012345",
            "prefix-sk-1234567890123456789012345",
            "a\u{0301}sk-12345678901234567890",
            " sk-12345678901234567890",
            "sk-1234567890123456789",
            "AKIAIOSFODNN7EXAMPLE",
            "AKIAIOSFODNN7EXAMPLEx",
            "ASIAIOSFODNN7EXAMPLE-",
            "AIzaSyD-1234567890123456789012345678901",
            "AIzaSyD-1234567890123456789012345678901x",
            "AIzaSyD-1234567890123456789012345678901_",
            "AIzaSyD-1234567890123456789012345678901 ",
            // 全部密钥前缀与 PEM 变体
            "-----BEGIN RSA PRIVATE KEY-----",
            "-----BEGIN ENCRYPTED PRIVATE KEY-----",
            "-----BEGIN PGP PRIVATE KEY BLOCK-----",
            "-----BEGIN  PRIVATE KEY-----",
            "-----BEGIN lowercase PRIVATE KEY-----",
            "rk_test_1234567890123456",
            "sk_live_123456789012345",
            "gho_123456789012345678901234567890123456",
            "ghu_123456789012345678901234567890123456",
            "ghs_123456789012345678901234567890123456",
            "ghr_123456789012345678901234567890123456",
            "ghx_123456789012345678901234567890123456",
            "github_pat_1234567890123456789012",
            "glpat-12345678901234567890",
            "xoxp-1234567890",
            "xoxs-1234567890",
            "xoxz-1234567890",
            "eyJhbGci.eyJzdWIi.",
            "eyJhb.eyJzdWIi.sig",
            // 100,000 字符截断边界：超出 100,000 字符之后的密钥不应触发
            String(repeating: "a", count: 100_005) + " sk-12345678901234567890",
            String(repeating: "a", count: 99_970) + " sk-12345678901234567890",
        ]

        for text in cases {
            #expect(SensitiveContent.contains(in: text) == referenceContains(text))
        }
    }
}
