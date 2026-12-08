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
}
