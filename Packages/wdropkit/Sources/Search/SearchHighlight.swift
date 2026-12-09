import Foundation

/// SE-06：在卡片中高亮匹配的文字。
///
/// 搜索词和 `ItemSearch` 相同：按空白分开，每个词按字面匹配，不区分大小写（和 trigram 全文索引、
/// 1–2 个字的子串匹配一致）。卡片上看得到的文字中，哪里出现了搜索词就高亮哪里。
public struct SearchHighlight: Sendable, Equatable {
    public let terms: [String]

    /// 只有空白字符时返回 nil。
    public init?(_ query: String) {
        self.init(terms: query.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    init?(terms: [String]) {
        guard !terms.isEmpty else { return nil }
        self.terms = terms
    }

    /// 文字中所有匹配的位置，按先后排列；重叠或相连的合并成一段。
    public func ranges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        if terms.count == 1 {
            let term = terms[0]
            var merged: [Range<String.Index>] = []
            var start = text.startIndex
            while start < text.endIndex,
                let range = text.range(of: term, options: .caseInsensitive, range: start..<text.endIndex)
            {
                if let last = merged.last, range.lowerBound <= last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
                } else {
                    merged.append(range)
                }
                start = range.upperBound
            }
            return merged
        }
        var found: [Range<String.Index>] = []
        for term in terms {
            var start = text.startIndex
            while start < text.endIndex,
                let range = text.range(of: term, options: .caseInsensitive, range: start..<text.endIndex)
            {
                found.append(range)
                start = range.upperBound
            }
        }
        guard !found.isEmpty else { return [] }
        found.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        merged.reserveCapacity(found.count)
        for range in found {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// 带样式的文字（富文本预览）中匹配的位置。
    public func ranges(in text: AttributedString) -> [Range<AttributedString.Index>] {
        let string = String(text.characters)
        let matches = ranges(in: string)
        guard !matches.isEmpty else { return [] }
        return matches.compactMap { Range(NSRange($0, in: string), in: text) }
    }

    /// 最先出现的匹配；很长的文字中不用找出所有的匹配。
    /// SE-06：由 App 按实际字体和卡片宽度判断这处匹配是否可见。
    public func firstRange(in text: String) -> Range<String.Index>? {
        guard !text.isEmpty else { return nil }
        var earliest: Range<String.Index>?
        for term in terms {
            // 已找到更靠前的起点时，后续词只需在起点之前（加上自身长度）范围内搜索。
            let searchEnd: String.Index
            if let earliest {
                searchEnd =
                    text.index(earliest.lowerBound, offsetBy: term.count, limitedBy: text.endIndex) ?? text.endIndex
            } else {
                searchEnd = text.endIndex
            }
            guard let range = text.range(of: term, options: .caseInsensitive, range: text.startIndex..<searchEnd)
            else { continue }
            if let current = earliest {
                if range.lowerBound < current.lowerBound { earliest = range }
            } else {
                earliest = range
            }
            if earliest?.lowerBound == text.startIndex { break }
        }
        return earliest
    }
}
