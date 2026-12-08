import Foundation
import Testing

@testable import Core

/// 文本变换（CB-26）。
struct TextTransformTests {
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    @Test func trimsAndChangesCase() {
        #expect(TextTransform.trimWhitespace.apply(to: "\n  hello world \t\n") == "hello world")
        #expect(TextTransform.uppercase.apply(to: "wdrop 暂存") == "WDROP 暂存")
        #expect(TextTransform.lowercase.apply(to: "WDROP 暂存") == "wdrop 暂存")
    }

    @Test func formatsJSONKeepingKeyOrderAndNumbers() {
        let json = #"{"b":1.10,"a":[1, 2,{}], "s":"x, {y}: \"z\"","e":[ ]}"#
        #expect(
            TextTransform.formatJSON.apply(to: json) == """
                {
                  "b": 1.10,
                  "a": [
                    1,
                    2,
                    {}
                  ],
                  "s": "x, {y}: \\"z\\"",
                  "e": []
                }
                """)
        #expect(
            TextTransform.minifyJSON.apply(to: "{\n  \"名字\" : \"张 三\",\r\n  \"n\" : [ 1 , 2 ]\n}")
                == #"{"名字":"张 三","n":[1,2]}"#)
    }

    /// 单条最大 20 MB（CB-06），变换在主线程进行：耗时必须和长度成正比。原来逐个 Unicode 标量拼接字符串，1 MB 就要约 5 s。
    @Test func formatsLargeJSONQuickly() throws {
        let row = #"{"名字":"张三","tags":["a","b"],"score":1.10}"#
        let json = "[" + Array(repeating: row, count: 40_000).joined(separator: ",") + "]"
        let start = ContinuousClock.now
        let formatted = try #require(TextTransform.formatJSON.apply(to: json))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(TextTransform.minifyJSON.apply(to: formatted) == json)
    }

    @Test func rejectsInvalidJSON() {
        #expect(TextTransform.formatJSON.apply(to: "{name: 1}") == nil)
        #expect(TextTransform.minifyJSON.apply(to: "不是 JSON") == nil)
    }

    @Test func encodesAndDecodesBase64() {
        #expect(TextTransform.base64Encode.apply(to: "你好, wdrop") == "5L2g5aW9LCB3ZHJvcA==")
        #expect(TextTransform.base64Decode.apply(to: "5L2g5aW9LCB3ZHJvcA==") == "你好, wdrop")
        // URL 安全的字母表、没有补位、带换行
        #expect(TextTransform.base64Decode.apply(to: "5L2g5aW9\nLCB3ZHJvcA") == "你好, wdrop")
        #expect(TextTransform.base64Decode.apply(to: "-_8") == nil)
        #expect(TextTransform.base64Decode.apply(to: "不是 base64") == nil)
    }

    @Test func encodesAndDecodesURLComponents() {
        #expect(TextTransform.urlEncode.apply(to: "a b&c=d/中文~") == "a%20b%26c%3Dd%2F%E4%B8%AD%E6%96%87~")
        #expect(TextTransform.urlDecode.apply(to: "a%20b%26c%3Dd%2F%E4%B8%AD%E6%96%87~") == "a b&c=d/中文~")
        #expect(TextTransform.urlDecode.apply(to: "%E4%B8") == nil)
    }

    @Test func convertsTimestampsToLocalDates() {
        #expect(TextTransform.timestamp.apply(to: " 1793000000\n", timeZone: shanghai) == "2026-10-26 15:33:20")
        #expect(TextTransform.timestamp.apply(to: "1793000000123", timeZone: shanghai) == "2026-10-26 15:33:20.123")
    }

    @Test func convertsDatesToTimestamps() {
        #expect(TextTransform.timestamp.apply(to: "2026-10-26 15:33:20", timeZone: shanghai) == "1793000000")
        #expect(TextTransform.timestamp.apply(to: "2026/10/26", timeZone: shanghai) == "1792944000")
        #expect(TextTransform.timestamp.apply(to: "2026-10-26T07:33:20Z", timeZone: shanghai) == "1793000000")
        #expect(TextTransform.timestamp.apply(to: "2026-10-26T15:33:20.5+08:00", timeZone: shanghai) == "1793000000")
        #expect(TextTransform.timestamp.apply(to: "明天", timeZone: shanghai) == nil)
        #expect(TextTransform.timestamp.apply(to: "2026-13-40", timeZone: shanghai) == nil)
    }
}
