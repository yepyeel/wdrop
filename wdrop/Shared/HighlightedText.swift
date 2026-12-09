import AppKit
import Search
import SwiftUI

extension EnvironmentValues {
    /// SE-06：卡片上要高亮的搜索词，由显示搜索结果的卡片区设置；没有搜索时为 nil。
    @Entry var searchHighlight: SearchHighlight?
}

extension SearchHighlight {
    /// 和系统「查找」一样的黄色底、黑色字，浅色和深色模式下都清楚。
    private nonisolated static let background = Color(nsColor: .findHighlightColor)

    nonisolated func highlighting(_ text: String) -> AttributedString {
        let matched = ranges(in: text)
        var attributed = AttributedString(text)
        guard !matched.isEmpty else { return attributed }
        for range in matched {
            guard let range = Range(range, in: attributed) else { continue }
            Self.mark(&attributed[range])
        }
        return attributed
    }

    /// 富文本预览：保留原有的样式，只给匹配的部分加上高亮。
    nonisolated func highlighting(_ text: AttributedString) -> AttributedString {
        let matched = ranges(in: text)
        guard !matched.isEmpty else { return text }
        var text = text
        for range in matched {
            Self.mark(&text[range])
        }
        return text
    }

    private nonisolated static func mark(_ text: inout AttributedSubstring) {
        text.swiftUI.backgroundColor = background
        text.swiftUI.foregroundColor = .black
    }
}

/// 卡片上的一段文字，搜索时高亮其中匹配的部分（SE-06）。
struct HighlightedText: View {
    private let text: String
    @Environment(\.searchHighlight) private var highlight

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        if let highlight {
            Text(highlight.highlighting(text))
        } else {
            Text(verbatim: text)
        }
    }
}
