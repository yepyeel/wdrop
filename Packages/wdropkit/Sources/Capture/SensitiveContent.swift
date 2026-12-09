import Foundation

/// 敏感内容识别（CB-15）：银行卡号、常见的密钥格式、JWT、PEM 私钥。识别到的剪贴板条目打码显示、
/// 不发送给分类服务，并按设置自动删除。
///
/// 宁可漏掉少数格式，也不把普通文字误判为敏感：误判的条目会被自动删除。用户可以在右键菜单中改标记（D-36）。
public enum SensitiveContent {
    /// 最多检查开头的这么多字：和全文索引保留的文字一样长（`ClipboardEntry.maximumSearchTextLength`）。
    static let maximumLength = 100_000

    public static func contains(in text: String) -> Bool {
        // 每个 Character 至少占 1 个 UTF-8 字节，字节数不超过上限时直接借用原文 UTF-8 缓冲，避免整段复制。
        if text.utf8.count <= maximumLength {
            if let result = text.utf8.withContiguousStorageIfAvailable({ scanUTF8($0) }) {
                return result
            }
            let copy = Array(text.utf8)
            return copy.withUnsafeBufferPointer { scanUTF8($0) }
        }
        let slice = text.prefix(maximumLength)
        if let result = slice.utf8.withContiguousStorageIfAvailable({ scanUTF8($0) }) {
            return result
        }
        let copy = Array(slice.utf8)
        return copy.withUnsafeBufferPointer { scanUTF8($0) }
    }

    // MARK: - 单趟零分配 UTF-8 扫描

    /// 精确等价于 10 条 ASCII 密钥/私钥正则与银行卡号正则（含边界、贪婪回溯和非重叠推进），单趟线性扫描。
    private static func scanUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 13 else { return false }

        // 第一步：极速线性扫描 10 类密钥/私钥锚点，同时记录是否出现过 ASCII 数字。
        var hasDigit = false
        var i = 0
        while i < count {
            let b = bytes[i]
            if b >= 0x30 && b <= 0x39 {
                hasDigit = true
            } else {
                switch b {
                case 0x2D:  // '-' → -----BEGIN ... PRIVATE KEY ...-----
                    if matchPEM(bytes, at: i) { return true }
                case 0x73:  // 's' → sk- / sk_live_ / sk_test_
                    if hasBoundaryBefore(bytes, at: i) {
                        if matchOpenAI(bytes, at: i) || matchStripe(bytes, at: i) { return true }
                    }
                case 0x72:  // 'r' → rk_live_ / rk_test_
                    if hasBoundaryBefore(bytes, at: i), matchStripe(bytes, at: i) { return true }
                case 0x67:  // 'g' → gh[pousr]_ / github_pat_ / glpat-
                    if hasBoundaryBefore(bytes, at: i) {
                        if matchGitHub(bytes, at: i) || matchGitHubPAT(bytes, at: i) || matchGitLab(bytes, at: i) {
                            return true
                        }
                    }
                case 0x41:  // 'A' → AKIA / ASIA / AIza
                    if hasBoundaryBefore(bytes, at: i) {
                        if matchAWS(bytes, at: i) || matchGoogleAPIKey(bytes, at: i) { return true }
                    }
                case 0x78:  // 'x' → xox[abprs]-
                    if hasBoundaryBefore(bytes, at: i), matchSlack(bytes, at: i) { return true }
                case 0x65:  // 'e' → eyJ...
                    if hasBoundaryBefore(bytes, at: i), matchJWT(bytes, at: i) { return true }
                default:
                    break
                }
            }
            i += 1
        }

        guard hasDigit else { return false }
        return scanCardNumbers(bytes)
    }

    // MARK: - 字符判定

    @inline(__always)
    private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    @inline(__always)
    private static func isUpperAlnum(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
    }

    @inline(__always)
    private static func isAlnum(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
    }

    @inline(__always)
    private static func isWordUnderscore(_ b: UInt8) -> Bool {
        isAlnum(b) || b == 0x5F
    }

    @inline(__always)
    private static func isWordDash(_ b: UInt8) -> Bool {
        isAlnum(b) || b == 0x5F || b == 0x2D
    }

    @inline(__always)
    private static func isAlnumDash(_ b: UInt8) -> Bool {
        isAlnum(b) || b == 0x2D
    }

    @inline(__always)
    private static func hasBoundaryBefore(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        index == 0 || !isWordDash(bytes[index - 1])
    }

    @inline(__always)
    private static func matchesLiteral(
        _ bytes: UnsafeBufferPointer<UInt8>, at index: Int, _ literal: [UInt8]
    ) -> Bool {
        let len = literal.count
        guard index + len <= bytes.count else { return false }
        for offset in 0..<len {
            if bytes[index + offset] != literal[offset] { return false }
        }
        return true
    }

    private static let pemBegin = Array("-----BEGIN ".utf8)
    private static let pemPrivateKey = Array("PRIVATE KEY".utf8)
    private static let pemBlock = Array(" BLOCK".utf8)
    private static let pemDashes = Array("-----".utf8)
    private static let githubPatPrefix = Array("github_pat_".utf8)
    private static let gitlabPrefix = Array("glpat-".utf8)

    /// `-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----`
    private static func matchPEM(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard matchesLiteral(bytes, at: start, pemBegin) else { return false }
        var pos = start + pemBegin.count
        let count = bytes.count
        while pos < count {
            if matchesLiteral(bytes, at: pos, pemPrivateKey) {
                var after = pos + pemPrivateKey.count
                if matchesLiteral(bytes, at: after, pemBlock) {
                    after += pemBlock.count
                }
                if matchesLiteral(bytes, at: after, pemDashes) {
                    return true
                }
            }
            // 读取一段 `[A-Z0-9]+ `
            let wordStart = pos
            while pos < count, isUpperAlnum(bytes[pos]) { pos += 1 }
            guard pos > wordStart, pos < count, bytes[pos] == 0x20 else { return false }
            pos += 1
        }
        return false
    }

    /// `sk-[A-Za-z0-9_-]{20,}`
    private static func matchOpenAI(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 23 <= bytes.count,
            bytes[start + 1] == 0x6B,  // 'k'
            bytes[start + 2] == 0x2D  // '-'
        else { return false }
        for offset in 3..<23 {
            if !isWordDash(bytes[start + offset]) { return false }
        }
        return true
    }

    /// `[rs]k_(?:live|test)_[A-Za-z0-9]{16,}`
    private static func matchStripe(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 24 <= bytes.count,
            bytes[start + 1] == 0x6B,  // 'k'
            bytes[start + 2] == 0x5F,  // '_'
            bytes[start + 7] == 0x5F  // '_'
        else { return false }
        let isLive =
            bytes[start + 3] == 0x6C && bytes[start + 4] == 0x69
            && bytes[start + 5] == 0x76 && bytes[start + 6] == 0x65
        let isTest =
            bytes[start + 3] == 0x74 && bytes[start + 4] == 0x65
            && bytes[start + 5] == 0x73 && bytes[start + 6] == 0x74
        guard isLive || isTest else { return false }
        for offset in 8..<24 {
            if !isAlnum(bytes[start + offset]) { return false }
        }
        return true
    }

    /// `gh[pousr]_[A-Za-z0-9]{36,}`
    private static func matchGitHub(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 40 <= bytes.count,
            bytes[start + 1] == 0x68,  // 'h'
            bytes[start + 3] == 0x5F  // '_'
        else { return false }
        let kind = bytes[start + 2]
        guard kind == 0x70 || kind == 0x6F || kind == 0x75 || kind == 0x73 || kind == 0x72 else { return false }
        for offset in 4..<40 {
            if !isAlnum(bytes[start + offset]) { return false }
        }
        return true
    }

    /// `github_pat_[A-Za-z0-9_]{22,}`
    private static func matchGitHubPAT(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 33 <= bytes.count, matchesLiteral(bytes, at: start, githubPatPrefix) else { return false }
        for offset in 11..<33 {
            if !isWordUnderscore(bytes[start + offset]) { return false }
        }
        return true
    }

    /// `glpat-[A-Za-z0-9_-]{20,}`
    private static func matchGitLab(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 26 <= bytes.count, matchesLiteral(bytes, at: start, gitlabPrefix) else { return false }
        for offset in 6..<26 {
            if !isWordDash(bytes[start + offset]) { return false }
        }
        return true
    }

    /// `(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])`
    private static func matchAWS(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 20 <= bytes.count,
            bytes[start + 2] == 0x49,  // 'I'
            bytes[start + 3] == 0x41,  // 'A'
            bytes[start + 1] == 0x4B || bytes[start + 1] == 0x53  // 'K' or 'S'
        else { return false }
        for offset in 4..<20 {
            if !isUpperAlnum(bytes[start + offset]) { return false }
        }
        if start + 20 < bytes.count, isAlnum(bytes[start + 20]) { return false }
        return true
    }

    /// `xox[abprs]-[A-Za-z0-9-]{10,}`
    private static func matchSlack(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 15 <= bytes.count,
            bytes[start + 1] == 0x6F,  // 'o'
            bytes[start + 2] == 0x78,  // 'x'
            bytes[start + 4] == 0x2D  // '-'
        else { return false }
        let kind = bytes[start + 3]
        guard kind == 0x61 || kind == 0x62 || kind == 0x70 || kind == 0x72 || kind == 0x73 else { return false }
        for offset in 5..<15 {
            if !isAlnumDash(bytes[start + offset]) { return false }
        }
        return true
    }

    /// `AIza[A-Za-z0-9_-]{35}(?![A-Za-z0-9_-])`
    private static func matchGoogleAPIKey(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard start + 39 <= bytes.count,
            bytes[start + 1] == 0x49,  // 'I'
            bytes[start + 2] == 0x7A,  // 'z'
            bytes[start + 3] == 0x61  // 'a'
        else { return false }
        for offset in 4..<39 {
            if !isWordDash(bytes[start + offset]) { return false }
        }
        if start + 39 < bytes.count, isWordDash(bytes[start + 39]) { return false }
        return true
    }

    /// `eyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*`
    private static func matchJWT(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        let count = bytes.count
        guard start + 18 <= count,
            bytes[start + 1] == 0x79,  // 'y'
            bytes[start + 2] == 0x4A  // 'J'
        else { return false }
        var pos = start + 3
        let firstEnd = pos
        while pos < count, isWordDash(bytes[pos]) { pos += 1 }
        guard pos - firstEnd >= 5, pos + 9 < count,
            bytes[pos] == 0x2E,  // '.'
            bytes[pos + 1] == 0x65,  // 'e'
            bytes[pos + 2] == 0x79,  // 'y'
            bytes[pos + 3] == 0x4A  // 'J'
        else { return false }
        pos += 4
        let secondStart = pos
        while pos < count, isWordDash(bytes[pos]) { pos += 1 }
        return pos - secondStart >= 5 && pos < count && bytes[pos] == 0x2E
    }

    /// 精确等价于 `(?<![0-9])[0-9](?:[ -]?[0-9]){12,18}(?![0-9])` 的贪婪回溯与非重叠推进，零堆分配。
    private static func scanCardNumbers(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        var digits = (
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0)
        )
        var endPositions = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0
        )

        var i = 0
        while i < count {
            let b = bytes[i]
            guard isDigit(b) else {
                i += 1
                continue
            }
            // `(?<![0-9])` 保障：若前面是数字，直接跳过整个连续数字段。
            if i > 0 && isDigit(bytes[i - 1]) {
                while i < count && isDigit(bytes[i]) { i += 1 }
                continue
            }

            var collected = 0
            var pos = i
            withUnsafeMutableBytes(of: &digits) { rawDigits in
                let dBuf = rawDigits.bindMemory(to: UInt8.self)
                withUnsafeMutableBytes(of: &endPositions) { rawEnds in
                    let eBuf = rawEnds.bindMemory(to: Int.self)
                    dBuf[0] = b &- 0x30
                    pos = i + 1
                    eBuf[0] = pos
                    collected = 1
                    while collected < 19 && pos < count {
                        let next = bytes[pos]
                        if isDigit(next) {
                            dBuf[collected] = next &- 0x30
                            pos += 1
                            eBuf[collected] = pos
                            collected += 1
                        } else if (next == 0x20 || next == 0x2D) && pos + 1 < count && isDigit(bytes[pos + 1]) {
                            dBuf[collected] = bytes[pos + 1] &- 0x30
                            pos += 2
                            eBuf[collected] = pos
                            collected += 1
                        } else {
                            break
                        }
                    }
                }
            }

            if collected >= 13 {
                var matchedEnd = -1
                var matchedLen = 0
                withUnsafeBytes(of: &endPositions) { rawEnds in
                    let eBuf = rawEnds.bindMemory(to: Int.self)
                    var len = collected
                    while len >= 13 {
                        let end = eBuf[len - 1]
                        if end == count || !isDigit(bytes[end]) {
                            matchedEnd = end
                            matchedLen = len
                            break
                        }
                        len -= 1
                    }
                }
                if matchedEnd >= 0 {
                    let valid = withUnsafeBytes(of: &digits) { rawDigits -> Bool in
                        let dBuf = rawDigits.bindMemory(to: UInt8.self)
                        let first = dBuf[0]
                        guard first >= 3 && first <= 6 else { return false }
                        var sum = 0
                        var doubleNext = false
                        var idx = matchedLen - 1
                        while idx >= 0 {
                            var d = Int(dBuf[idx])
                            if doubleNext {
                                d &*= 2
                                if d > 9 { d &-= 9 }
                            }
                            sum &+= d
                            doubleNext.toggle()
                            idx -= 1
                        }
                        return sum % 10 == 0
                    }
                    if valid { return true }
                    // 与 `NSRegularExpression.matches(in:)` 一致：非重叠推进到本次匹配末尾之后。
                    i = matchedEnd
                    continue
                }
            }

            // 未能匹配，跳过从 `i` 开始的连续数字段（其中任何位置都不满足 `(?<![0-9])`）。
            while i < count && isDigit(bytes[i]) { i += 1 }
        }
        return false
    }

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
