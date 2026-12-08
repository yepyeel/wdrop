import Foundation
import Testing

@testable import Search

/// SE-06：在卡片中高亮匹配的文字。
struct SearchHighlightTests {
    private func highlighted(_ text: String, _ query: String) throws -> [String] {
        let highlight = try #require(SearchHighlight(query))
        return highlight.ranges(in: text).map { String(text[$0]) }
    }

    @Test func blankQueryHighlightsNothing() {
        #expect(SearchHighlight("  \n") == nil)
        #expect(ItemSearch(query: " ", in: .zone(.clipboard), limit: 10).highlight == nil)
    }

    /// 搜索词和搜索本身一致：按空白分开，每个词都高亮，不区分大小写，引号和通配符按字面匹配。
    @Test func highlightsEveryTermLikeTheSearch() throws {
        let search = ItemSearch(query: "invoice  预算", in: .zone(.clipboard), limit: 10)
        #expect(search.highlight?.terms == ["invoice", "预算"])

        #expect(try highlighted("Invoice 和 INVOICE：预算表", "invoice 预算") == ["Invoice", "INVOICE", "预算"])
        #expect(try highlighted("100% \"done\"", "0% \"done\"") == ["0%", "\"done\""])
        #expect(try highlighted("没有匹配", "invoice").isEmpty)
    }

    /// 重叠、相连的匹配合并成一段，不会叠两层高亮。
    @Test func overlappingMatchesAreMerged() throws {
        #expect(try highlighted("第四季度预算草稿", "预算 算草 草稿") == ["预算草稿"])
        #expect(try highlighted("aaaa", "aa") == ["aaaa"])
    }

    /// 富文本：emoji 等占两个 UTF-16 单元的字符在前面时，位置也不偏。
    @Test func findsRangesInStyledText() throws {
        var text = AttributedString("👋 Hello ")
        text.append(AttributedString("World"))
        let highlight = try #require(SearchHighlight("hello world"))

        #expect(highlight.ranges(in: text).map { String(text[$0].characters) } == ["Hello", "World"])
    }

    /// 预览定位使用文字中最早的一处匹配，不受输入搜索词的顺序影响。
    @Test func firstMatchUsesTextOrder() throws {
        let text = "👋 预算在前，invoice 在后"
        let highlight = try #require(SearchHighlight("invoice 预算"))
        let match = try #require(highlight.firstRange(in: text))
        #expect(String(text[match]) == "预算")
        #expect(NSRange(match, in: text).location == 3)
    }

    @Test func firstMatchUsesTheSameLiteralRules() throws {
        let highlight = try #require(SearchHighlight("0% \"done\""))
        let text = "100% \"DONE\""
        let match = try #require(highlight.firstRange(in: text))
        #expect(String(text[match]) == "0%")
        #expect(highlight.firstRange(in: "没有匹配") == nil)
    }
}
