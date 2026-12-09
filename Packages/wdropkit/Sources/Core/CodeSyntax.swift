import Foundation

/// 大预览中代码的语法高亮（CB-27）。不加第三方依赖（D-18、D-53）：先按文字判断是不是代码、大致属于哪一类语法，
/// 再标出关键字、字符串、注释、数字等。只是常见语言的近似着色，不做完整的语法分析。
public enum CodeSyntax {
    /// 几类常见的语法：注释和字符串的写法、关键字各不相同。
    public enum Language: Sendable, Equatable {
        /// C、C++、Swift、Java、Kotlin、JavaScript、TypeScript、Go、Rust、C#、PHP 等：`//`、`/* */` 注释。
        case cFamily
        /// Python、Ruby、Shell、YAML、TOML 等：`#` 注释。
        case script
        /// `--` 注释，关键字不区分大小写。
        case sql
        case json
        /// HTML、XML：标签、属性、`<!-- -->` 注释。
        case markup
    }

    public enum TokenKind: Sendable, Equatable {
        case keyword, string, comment, number
        /// HTML、XML 的标签。
        case tag
        /// HTML、XML 的属性名，JSON 的键。
        case attribute
    }

    public struct Token: Sendable, Equatable {
        public let kind: TokenKind
        public let range: Range<String.Index>
    }

    /// 判断时最多看开头多少个字，很长的文字不必全部读完。
    static let sampleLimit = 8_000

    /// 文字是不是代码、属于哪一类；不像代码时返回 nil。
    /// - Parameter isKnownCode: 已经知道是代码（如分类为「代码」「配置命令」），只判断属于哪一类。
    public static func language(of text: String, isKnownCode: Bool = false) -> Language? {
        let sample = text.prefix(sampleLimit)
        guard let first = sample.first(where: { !$0.isWhitespace }) else { return nil }
        if first == "{" || first == "[", isValidJSON(text, opening: first) {
            return .json
        }
        if first == "<", isMarkup(sample) { return .markup }
        let lines = Array(
            sample.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .prefix(200))
        var cachedLooksLikeCode: Bool?
        func linesLookLikeCode() -> Bool {
            if let cachedLooksLikeCode { return cachedLooksLikeCode }
            let value = looksLikeCode(lines)
            cachedLooksLikeCode = value
            return value
        }
        // CB-27：SQL 可能以多行说明开头，判断代码特征时也看去掉开头注释后的正文。
        if let statement = sqlStatement(in: lines),
            isKnownCode || linesLookLikeCode()
                || looksLikeCode(statement.split(whereSeparator: \.isNewline).map(String.init))
        {
            return .sql
        }
        guard isKnownCode || linesLookLikeCode() else { return nil }
        return family(of: lines)
    }

    private static func isValidJSON(_ text: String, opening: Character) -> Bool {
        let expectedClosing: Character = opening == "{" ? "}" : "]"
        guard text.last(where: { !$0.isWhitespace }) == expectedClosing else { return false }
        let valid: Bool? = text.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress else { return false }
            let data = Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: buffer.count, deallocator: .none)
            return (try? JSONSerialization.jsonObject(with: data)) != nil
        }
        if let valid { return valid }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }

    /// 文字中要着色的部分，按先后排列，互不重叠。
    public static func tokens(in text: String, language: Language) -> [Token] {
        let rawTokens: [Scanner.RawToken] =
            text.utf8.withContiguousStorageIfAvailable { buffer in
                var scanner = Scanner(bytes: buffer, language: language)
                scanner.scan()
                return scanner.tokens
            }
            ?? {
                let copy = Array(text.utf8)
                return copy.withUnsafeBufferPointer { buffer in
                    var scanner = Scanner(bytes: buffer, language: language)
                    scanner.scan()
                    return scanner.tokens
                }
            }()
        // 偏移量依次递增，逐段前移索引，不必每次从头数
        let utf8 = text.utf8
        var index = utf8.startIndex
        var offset = 0
        var result: [Token] = []
        result.reserveCapacity(rawTokens.count)
        for token in rawTokens {
            let lowerDelta = token.range.lowerBound - offset
            if lowerDelta > 0 {
                index = utf8.index(index, offsetBy: lowerDelta)
                offset = token.range.lowerBound
            }
            let lower = index
            let upperDelta = token.range.upperBound - offset
            if upperDelta > 0 {
                index = utf8.index(index, offsetBy: upperDelta)
                offset = token.range.upperBound
            }
            result.append(Token(kind: token.kind, range: lower..<index))
        }
        return result
    }

    // MARK: - 是不是代码

    private static func isMarkup(_ text: Substring) -> Bool {
        let opening = text.drop(while: \.isWhitespace).dropFirst().first
        guard let opening, opening.isLetter || opening == "!" || opening == "?" else { return false }
        return text.contains("</") || text.contains("/>") || text.hasPrefix("<?xml") || text.contains("<!DOCTYPE")
    }

    /// 一半以上的行像代码，且至少有一行有明确的代码特征。只有括号结尾这类特征的文字（如「周三开会（302 室）」）不算。
    private static func looksLikeCode(_ lines: [String]) -> Bool {
        guard !lines.isEmpty else { return false }
        var strong = 0
        var weak = 0
        for line in lines {
            if hasStrongSignal(line) {
                strong += 1
            } else if hasWeakSignal(line) {
                weak += 1
            }
        }
        return strong > 0 && (strong + weak) * 2 >= lines.count
    }

    private static let strongEndings: Set<Character> = [";", "{", "}"]
    private static let weakEndings: Set<Character> = [")", "(", "[", "]", ",", ":"]
    private static let operators = ["=>", "->", "==", "!=", "&&", "||", "::", ":=", "+=", "-=", "</", "/>"]
    private static let lineStarts = ["//", "/*", "#!", "-- ", "<!--", "$ ", "#include", "#import", "#define"]
    /// 命令行中常见、正文里很少小写开头的命令，单独一行（如 `git status`）就算代码。
    private static let commandWords: Set<Substring> = [
        "sudo", "git", "npm", "npx", "yarn", "pnpm", "brew", "pip", "pip3", "docker", "kubectl", "curl", "wget", "cd",
        "ls", "mkdir", "rm", "cp", "mv", "chmod", "chown", "ssh", "scp", "echo", "export", "xcodebuild", "xcrun",
        "cargo", "grep", "launchctl", "killall", "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "ALTER", "DROP",
    ]
    /// 代码中常见的开头，但也可能是普通的英文（如 let me know、try again），同一行还要有代码的符号。
    private static let codeWords: Set<Substring> = [
        "def", "class", "func", "function", "fn", "const", "let", "var", "val", "return", "if", "else", "elif", "for",
        "while", "switch", "case", "struct", "enum", "interface", "protocol", "extension", "public", "private",
        "static", "package", "use", "using", "namespace", "async", "await", "try", "catch", "select", "insert",
        "update", "delete", "create", "alter", "drop", "with", "swift", "python", "python3", "node", "go", "make",
    ]

    private static let assignmentRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z_$][\w.\[\]$]*\s*[-+*/]?=\s*[^=\s]"#)

    private static func hasStrongSignal(_ line: String) -> Bool {
        if let last = line.last, strongEndings.contains(last) { return true }
        if lineStarts.contains(where: line.hasPrefix) || operators.contains(where: line.contains) { return true }
        let word = line.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        if !word.isEmpty, line.dropFirst(word.count).first?.isWhitespace == true {
            if commandWords.contains(word) || word == "import" || (word == "from" && line.contains(" import ")) {
                return true
            }
            if codeWords.contains(word), hasCodeSymbol(line) { return true }
        }
        // 赋值：`name = 值`、`obj.prop = 值`（先做零分配首字节与 `=` 快速过滤，再执行预编译正则）
        guard let firstByte = line.utf8.first,
            (firstByte >= 0x41 && firstByte <= 0x5A) || (firstByte >= 0x61 && firstByte <= 0x7A)
                || firstByte == UInt8(ascii: "_") || firstByte == UInt8(ascii: "$"),
            line.utf8.contains(UInt8(ascii: "="))
        else { return false }
        let nsRange = NSRange(location: 0, length: line.utf16.count)
        return assignmentRegex.firstMatch(in: line, range: nsRange) != nil
    }

    private static func hasCodeSymbol(_ line: String) -> Bool {
        line.contains("=") || line.contains("{") || line.contains(";") || line.hasSuffix(":")
            || (line.contains("(") && line.contains(")"))
    }

    private static func hasWeakSignal(_ line: String) -> Bool {
        if let last = line.last, weakEndings.contains(last) { return true }
        // 缩进的行在代码中常见；这里的行已经去掉了缩进，只看是否以注释或装饰器开头
        return line.hasPrefix("#") || line.hasPrefix("@") || line.hasPrefix("*")
    }

    private static let scriptStarts: Set<Substring> = [
        "def", "elif", "import", "from", "echo", "export", "cd", "sudo", "git", "npm", "yarn", "pnpm", "brew", "pip",
        "pip3", "python", "python3", "node", "docker", "kubectl", "curl", "swift", "xcodebuild", "cargo", "make", "ls",
        "mkdir", "rm", "cp", "mv", "chmod", "ssh", "require", "puts", "end", "fi", "done", "then", "do",
    ]

    /// CB-27：跳过 SQL 开头的行注释和块注释，保留块注释结束后同一行的语句。
    /// 只有注释或注释未闭合时不判断为 SQL，注释中的关键字也不作为依据。
    private static func sqlStatement(in lines: [String]) -> Substring? {
        var statement = lines.joined(separator: "\n")[...]
        while true {
            statement = statement.drop(while: \.isWhitespace)
            if statement.hasPrefix("--") {
                statement = statement.drop(while: { !$0.isNewline })
            } else if statement.hasPrefix("/*") {
                guard let end = statement.dropFirst(2).range(of: "*/") else { return nil }
                statement = statement[end.upperBound...]
            } else {
                break
            }
        }
        guard SQLStatementPrefix(statement).isSQL else { return nil }
        return statement
    }

    private static let pythonBlockStarters: Set<Substring> = [
        "def", "class", "if", "elif", "else", "for", "while", "try", "except", "with",
    ]

    /// 其余代码属于哪一类：看注释的写法和常见的开头。
    private static func family(of lines: [String]) -> Language {
        guard let first = lines.first else { return .cFamily }
        if first.hasPrefix("#!") { return .script }
        if SQLStatementPrefix(lines.joined(separator: "\n")).isShellSelect { return .script }
        var script = 0
        var c = 0
        for line in lines {
            let word = line.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            if line.hasPrefix("# ") || line.hasPrefix("$ ") || scriptStarts.contains(word) { script += 1 }
            if line.hasPrefix("//") || line.hasPrefix("/*") || line.hasSuffix(";") || line.hasSuffix("{")
                || line.hasSuffix("}") || line.hasPrefix("#include") || line.hasPrefix("#import")
            {
                c += 1
            }
            // Python 的代码块以冒号结尾
            if line.hasSuffix(":"), pythonBlockStarters.contains(word) {
                script += 1
            }
        }
        return script > c ? .script : .cFamily
    }

    // MARK: - 关键字

    static let cFamilyKeywords: Set<String> = [
        "abstract", "actor", "any", "as", "associatedtype", "async", "await", "bool", "boolean", "break", "byte",
        "case",
        "catch", "char", "class", "const", "constexpr", "continue", "convenience", "default", "defer", "deinit",
        "delete",
        "do", "double", "dynamic", "else", "enum", "explicit", "export", "extends", "extension", "extern",
        "fallthrough", "false", "fileprivate", "final", "finally", "float", "fn", "for", "friend", "func", "function",
        "go", "goto", "guard", "if", "impl", "implements", "import", "in", "indirect", "init", "inline", "inout", "int",
        "interface", "internal", "is", "lazy", "let", "long", "loop", "match", "mod", "module", "move", "mut",
        "mutating", "namespace", "new", "nil", "noexcept", "nonisolated", "null", "nullptr", "open", "operator",
        "override", "package", "private", "protected", "protocol", "pub", "public", "readonly", "register", "required",
        "rethrows", "return", "sealed", "self", "Self", "short", "signed", "some", "static", "struct", "super",
        "switch", "template", "this", "throw", "throws", "trait", "true", "try", "typealias", "typedef", "typename",
        "typeof", "undefined", "union", "unsafe", "unsigned", "use", "using", "val", "var", "virtual", "void",
        "volatile", "weak", "when", "where", "while", "yield",
    ]

    static let scriptKeywords: Set<String> = [
        "alias", "and", "as", "assert", "async", "await", "begin", "break", "case", "class", "continue", "def", "del",
        "do", "done", "elif", "else", "elsif", "end", "ensure", "esac", "except", "export", "false", "False", "fi",
        "finally", "for", "from", "function", "global", "if", "import", "in", "is", "lambda", "local", "module",
        "next", "nil", "None", "nonlocal", "not", "null", "or", "pass", "raise", "readonly", "require", "rescue",
        "retry", "return", "self", "source", "then", "true", "True", "try", "unless", "unset", "until", "when", "while",
        "with", "yield",
    ]

    /// 小写；SQL 的关键字不区分大小写。
    static let sqlKeywords: Set<String> = [
        "add", "all", "alter", "and", "as", "asc", "begin", "between", "by", "case", "check", "column", "commit",
        "constraint", "create", "cross", "database", "default", "delete", "desc", "distinct", "drop", "else", "end",
        "exists", "explain", "false", "foreign", "from", "full", "group", "having", "if", "in", "index", "inner",
        "insert", "into", "is", "join", "key", "left", "like", "limit", "not", "null", "offset", "on", "or", "order",
        "outer", "primary", "references", "returning", "right", "rollback", "select", "set", "table", "then",
        "transaction", "true", "union", "unique", "update", "using", "values", "view", "when", "where", "with",
    ]

    static let jsonKeywords: Set<String> = ["true", "false", "null"]

    /// 按首字母分桶的只读 UTF-8 字节表，避免扫描每个标识符时分配 `String`。
    fileprivate static let cFamilyKeywordTable = KeywordTable(cFamilyKeywords, caseInsensitive: false)
    fileprivate static let scriptKeywordTable = KeywordTable(scriptKeywords, caseInsensitive: false)
    fileprivate static let sqlKeywordTable = KeywordTable(sqlKeywords, caseInsensitive: true)
}

private struct KeywordTable: Sendable {
    let minLength: Int
    let maxLength: Int
    let caseInsensitive: Bool
    /// 26 个桶，按折叠后的首字母 `a...z` 索引。
    let buckets: [[[UInt8]]]

    init(_ words: Set<String>, caseInsensitive: Bool) {
        self.caseInsensitive = caseInsensitive
        var minLen = Int.max
        var maxLen = 0
        var buckets = Array(repeating: [[UInt8]](), count: 26)
        for word in words {
            let bytes = Array(word.utf8)
            minLen = min(minLen, bytes.count)
            maxLen = max(maxLen, bytes.count)
            if let first = bytes.first {
                let folded = (first >= 0x41 && first <= 0x5A) ? first &+ 0x20 : first
                if folded >= 0x61 && folded <= 0x7A {
                    buckets[Int(folded - 0x61)].append(bytes)
                }
            }
        }
        self.minLength = minLen
        self.maxLength = maxLen
        self.buckets = buckets
    }

    @inline(__always)
    func contains(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let length = end - start
        guard length >= minLength && length <= maxLength else { return false }
        let first = bytes[start]
        let foldedFirst = (first >= 0x41 && first <= 0x5A) ? first &+ 0x20 : first
        guard foldedFirst >= 0x61 && foldedFirst <= 0x7A else { return false }
        let bucket = buckets[Int(foldedFirst - 0x61)]
        if caseInsensitive {
            for word in bucket where word.count == length {
                var matched = true
                for offset in 0..<length {
                    var b = bytes[start + offset]
                    if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                    if b != word[offset] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
        } else {
            for word in bucket where word.count == length {
                if word[0] != first { continue }
                var matched = true
                for offset in 1..<length {
                    if bytes[start + offset] != word[offset] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
        }
        return false
    }
}

// MARK: - 扫描

/// 按字节扫描：要着色的符号都是 ASCII，多字节的字符只会出现在字符串、注释和名称中，不会被切开。
private struct Scanner {
    struct RawToken {
        let kind: CodeSyntax.TokenKind
        let range: Range<Int>
    }

    let bytes: UnsafeBufferPointer<UInt8>
    let language: CodeSyntax.Language
    var position = 0
    var tokens: [RawToken] = []
    /// 非 SQL 语言中，已扫描并确认到某位置仍未闭合的引号（含 `\'` 触发的场景），避免 O(N²) 重复回扫。
    private var failedDoubleQuoteEnd = -1
    private var failedSingleQuoteEnd = -1
    private var failedBacktickEnd = -1

    init(bytes: UnsafeBufferPointer<UInt8>, language: CodeSyntax.Language) {
        self.bytes = bytes
        self.language = language
        tokens.reserveCapacity(min(bytes.count / 16, 4_096))
    }

    @inline(__always)
    private func byte(at index: Int) -> UInt8? {
        index < bytes.count ? bytes[index] : nil
    }

    @inline(__always)
    private func matches(_ a: UInt8, _ b: UInt8, at index: Int) -> Bool {
        index + 1 < bytes.count && bytes[index] == a && bytes[index + 1] == b
    }

    @inline(__always)
    private func matches(_ a: UInt8, _ b: UInt8, _ c: UInt8, at index: Int) -> Bool {
        index + 2 < bytes.count && bytes[index] == a && bytes[index + 1] == b && bytes[index + 2] == c
    }

    @inline(__always)
    private func matches(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, at index: Int) -> Bool {
        index + 3 < bytes.count && bytes[index] == a && bytes[index + 1] == b && bytes[index + 2] == c
            && bytes[index + 3] == d
    }

    @inline(__always)
    private mutating func add(_ kind: CodeSyntax.TokenKind, from start: Int, to end: Int) {
        guard end > start else { return }
        tokens.append(RawToken(kind: kind, range: start..<end))
    }

    mutating func scan() {
        if language == .markup {
            scanMarkup()
            return
        }
        let count = bytes.count
        while position < count {
            let start = position
            let current = bytes[position]
            if scanComment() || scanString() {
                continue
            }
            if Self.isDigit(current), !isIdentifierByte(before: start) {
                scanNumber()
                add(.number, from: start, to: position)
            } else if Self.isIdentifierStart(current) || (current == UInt8(ascii: "@") && language != .sql)
                || (current == UInt8(ascii: "#") && language == .cFamily && isLineStart(start))
            {
                scanIdentifier()
                if isKeyword(from: start, to: position) {
                    add(.keyword, from: start, to: position)
                }
            } else {
                position += 1
            }
        }
    }

    // MARK: 注释

    private mutating func scanComment() -> Bool {
        let start = position
        switch language {
        case .cFamily:
            if matches(UInt8(ascii: "/"), UInt8(ascii: "/"), at: start) {
                skipLine()
            } else if matches(UInt8(ascii: "/"), UInt8(ascii: "*"), at: start) {
                skip(past: UInt8(ascii: "*"), UInt8(ascii: "/"), from: start + 2)
            } else {
                return false
            }
        case .script:
            // `#` 在行首或空白之后才是注释，`$#`、`a#b` 不是
            guard bytes[start] == UInt8(ascii: "#"), isLineStart(start) || Self.isSpace(bytes[start - 1]) else {
                return false
            }
            skipLine()
        case .sql:
            if matches(UInt8(ascii: "-"), UInt8(ascii: "-"), at: start) {
                skipLine()
            } else if matches(UInt8(ascii: "/"), UInt8(ascii: "*"), at: start) {
                skip(past: UInt8(ascii: "*"), UInt8(ascii: "/"), from: start + 2)
            } else {
                return false
            }
        case .json, .markup:
            return false
        }
        add(.comment, from: start, to: position)
        return true
    }

    private mutating func skipLine() {
        let count = bytes.count
        while position < count, !Self.isNewline(bytes[position]) { position += 1 }
    }

    /// 跳到两字节结束符之后；没有结束时到文字末尾。
    private mutating func skip(past a: UInt8, _ b: UInt8, from index: Int) {
        var index = index
        let count = bytes.count
        while index + 1 < count {
            if bytes[index] == a && bytes[index + 1] == b {
                position = index + 2
                return
            }
            index += 1
        }
        position = count
    }

    /// 跳到三字节结束符之后；没有结束时到文字末尾。
    private mutating func skip(past a: UInt8, _ b: UInt8, _ c: UInt8, from index: Int) {
        var index = index
        let count = bytes.count
        while index + 2 < count {
            if bytes[index] == a && bytes[index + 1] == b && bytes[index + 2] == c {
                position = index + 3
                return
            }
            index += 1
        }
        position = count
    }

    // MARK: 字符串

    @inline(__always)
    private func isQuote(_ byte: UInt8) -> Bool {
        switch language {
        case .cFamily, .script, .sql:
            byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") || byte == UInt8(ascii: "`")
        case .json:
            byte == UInt8(ascii: "\"")
        case .markup:
            false
        }
    }

    private mutating func scanString() -> Bool {
        let start = position
        let quote = bytes[start]
        guard isQuote(quote) else { return false }
        // Swift、Python 的三引号字符串可以跨行
        if quote != UInt8(ascii: "`"), language == .cFamily || language == .script,
            byte(at: start + 1) == quote, byte(at: start + 2) == quote
        {
            skip(past: quote, quote, quote, from: start + 3)
            add(.string, from: start, to: position)
            return true
        }
        if language != .sql {
            if quote == UInt8(ascii: "\"") && start < failedDoubleQuoteEnd { return false }
            if quote == UInt8(ascii: "'") && start < failedSingleQuoteEnd { return false }
            if quote == UInt8(ascii: "`") && start < failedBacktickEnd { return false }
        }
        // JavaScript 的模板字符串可以跨行；其他引号到行尾还没结束就不当作字符串（如 Rust 的 'a、英文的撇号）
        let isMultiline = quote == UInt8(ascii: "`") && language == .cFamily
        let count = bytes.count
        var index = start + 1
        while index < count {
            let current = bytes[index]
            if current == UInt8(ascii: "\\"), language != .sql {
                index += 2
                continue
            }
            if current == quote {
                // SQL 用两个单引号表示一个
                if language == .sql, byte(at: index + 1) == quote {
                    index += 2
                    continue
                }
                position = index + 1
                add(isJSONKey(after: position) ? .attribute : .string, from: start, to: position)
                return true
            }
            if Self.isNewline(current), !isMultiline { break }
            index += 1
        }
        if language != .sql {
            let failEnd = min(index, count)
            if quote == UInt8(ascii: "\"") {
                failedDoubleQuoteEnd = max(failedDoubleQuoteEnd, failEnd)
            } else if quote == UInt8(ascii: "'") {
                failedSingleQuoteEnd = max(failedSingleQuoteEnd, failEnd)
            } else {
                failedBacktickEnd = max(failedBacktickEnd, failEnd)
            }
        }
        return false
    }

    /// JSON 中后面跟着冒号的字符串是键。
    private func isJSONKey(after index: Int) -> Bool {
        guard language == .json else { return false }
        var index = index
        while let current = byte(at: index), Self.isSpace(current) || Self.isNewline(current) { index += 1 }
        return byte(at: index) == UInt8(ascii: ":")
    }

    // MARK: 数字和名称

    private mutating func scanNumber() {
        if bytes[position] == UInt8(ascii: "0"), let prefix = byte(at: position + 1),
            prefix == UInt8(ascii: "x") || prefix == UInt8(ascii: "X") || prefix == UInt8(ascii: "b")
                || prefix == UInt8(ascii: "B") || prefix == UInt8(ascii: "o")
        {
            position += 2
            while let current = byte(at: position), Self.isHexDigit(current) || current == UInt8(ascii: "_") {
                position += 1
            }
            return
        }
        while let current = byte(at: position), Self.isDigit(current) || current == UInt8(ascii: "_") {
            position += 1
        }
        // 小数点后面是数字才算小数，`1..<5` 中的点不是
        if byte(at: position) == UInt8(ascii: "."), let next = byte(at: position + 1), Self.isDigit(next) {
            position += 1
            while let current = byte(at: position), Self.isDigit(current) || current == UInt8(ascii: "_") {
                position += 1
            }
        }
        if let current = byte(at: position), current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
            var index = position + 1
            if let sign = byte(at: index), sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { index += 1 }
            if let digit = byte(at: index), Self.isDigit(digit) {
                position = index
                while let current = byte(at: position), Self.isDigit(current) { position += 1 }
            }
        }
        // 类型后缀，如 10u、1.5f、100L
        while let current = byte(at: position), Self.isLetter(current) { position += 1 }
    }

    private mutating func scanIdentifier() {
        position += 1
        let count = bytes.count
        while position < count, Self.isIdentifierByte(bytes[position]) { position += 1 }
    }

    private func isKeyword(from start: Int, to end: Int) -> Bool {
        let first = bytes[start]
        // `@MainActor`、`#include` 这类属性和指令都着色
        if first == UInt8(ascii: "@") || first == UInt8(ascii: "#") { return end - start > 1 }
        // `obj.match`、`x.default` 是成员，不是关键字
        if start > 0, bytes[start - 1] == UInt8(ascii: ".") { return false }
        switch language {
        case .cFamily:
            return CodeSyntax.cFamilyKeywordTable.contains(bytes, start: start, end: end)
        case .script:
            return CodeSyntax.scriptKeywordTable.contains(bytes, start: start, end: end)
        case .sql:
            return CodeSyntax.sqlKeywordTable.contains(bytes, start: start, end: end)
        case .json:
            let length = end - start
            if length == 4 {
                return
                    (bytes[start] == UInt8(ascii: "t") && bytes[start + 1] == UInt8(ascii: "r")
                    && bytes[start + 2] == UInt8(ascii: "u") && bytes[start + 3] == UInt8(ascii: "e"))
                    || (bytes[start] == UInt8(ascii: "n") && bytes[start + 1] == UInt8(ascii: "u")
                        && bytes[start + 2] == UInt8(ascii: "l") && bytes[start + 3] == UInt8(ascii: "l"))
            }
            if length == 5 {
                return bytes[start] == UInt8(ascii: "f") && bytes[start + 1] == UInt8(ascii: "a")
                    && bytes[start + 2] == UInt8(ascii: "l") && bytes[start + 3] == UInt8(ascii: "s")
                    && bytes[start + 4] == UInt8(ascii: "e")
            }
            return false
        case .markup:
            return false
        }
    }

    private func isIdentifierByte(before index: Int) -> Bool {
        index > 0 && Self.isIdentifierByte(bytes[index - 1])
    }

    private func isLineStart(_ index: Int) -> Bool {
        var index = index - 1
        while index >= 0, Self.isSpace(bytes[index]) { index -= 1 }
        return index < 0 || Self.isNewline(bytes[index])
    }

    // MARK: HTML、XML

    private mutating func scanMarkup() {
        let count = bytes.count
        while position < count {
            if matches(UInt8(ascii: "<"), UInt8(ascii: "!"), UInt8(ascii: "-"), UInt8(ascii: "-"), at: position) {
                let start = position
                skip(past: UInt8(ascii: "-"), UInt8(ascii: "-"), UInt8(ascii: ">"), from: position + 4)
                add(.comment, from: start, to: position)
            } else if bytes[position] == UInt8(ascii: "<"), let next = byte(at: position + 1),
                Self.isLetter(next) || next == UInt8(ascii: "/") || next == UInt8(ascii: "!")
                    || next == UInt8(ascii: "?")
            {
                scanTag()
            } else {
                position += 1
            }
        }
    }

    /// `<name 属性="值">`：标签名和括号是标签，属性名是属性，值是字符串。
    private mutating func scanTag() {
        let start = position
        position += 1
        // `</`、`<!`、`<?` 之后才是标签名；`<br/>` 中的斜杠属于结尾
        if let current = byte(at: position),
            current == UInt8(ascii: "/") || current == UInt8(ascii: "!") || current == UInt8(ascii: "?")
        {
            position += 1
        }
        while let current = byte(at: position),
            Self.isIdentifierByte(current)
                || current == UInt8(ascii: ":") || current == UInt8(ascii: "-") || current == UInt8(ascii: ".")
        {
            position += 1
        }
        add(.tag, from: start, to: position)
        while let current = byte(at: position) {
            if current == UInt8(ascii: ">") {
                add(.tag, from: position, to: position + 1)
                position += 1
                return
            }
            if current == UInt8(ascii: "/") || current == UInt8(ascii: "?"), byte(at: position + 1) == UInt8(ascii: ">")
            {
                add(.tag, from: position, to: position + 2)
                position += 2
                return
            }
            if current == UInt8(ascii: "\"") || current == UInt8(ascii: "'") {
                let valueStart = position
                var index = position + 1
                while index < bytes.count, bytes[index] != current { index += 1 }
                position = min(index + 1, bytes.count)
                add(.string, from: valueStart, to: position)
            } else if Self.isIdentifierStart(current) {
                let nameStart = position
                while let next = byte(at: position),
                    Self.isIdentifierByte(next) || next == UInt8(ascii: "-") || next == UInt8(ascii: ":")
                {
                    position += 1
                }
                add(.attribute, from: nameStart, to: position)
            } else if current == UInt8(ascii: "<") {
                // 没有闭合的标签，交给外层重新开始
                return
            } else {
                position += 1
            }
        }
    }

    // MARK: 字符类别

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
    private static func isHexDigit(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }
    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
    private static func isNewline(_ byte: UInt8) -> Bool { byte == 0x0A || byte == 0x0D }
    /// 多字节字符（如中文变量名）也算名称的一部分，不会被切开。
    private static func isIdentifierStart(_ byte: UInt8) -> Bool {
        isLetter(byte) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
    }
    private static func isIdentifierByte(_ byte: UInt8) -> Bool { isIdentifierStart(byte) || isDigit(byte) }
}
