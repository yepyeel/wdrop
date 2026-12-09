/// CB-27、D-53：只判断 SQL 开头的语句形状，不校验完整 SQL。
/// 先分开注释、引用名称、字符串和符号，避免名称里的空格或正文中的注释改变判断。
struct SQLStatementPrefix {
    private enum Token: Equatable {
        case word(String)
        case identifier, literal
        case symbol(Character)

        var isIdentifier: Bool {
            switch self {
            case .identifier: true
            case .word(let word): word.first.map { $0.isLetter || $0 == "_" } ?? false
            default: false
            }
        }
    }

    private let tokens: [Token]
    private let firstWordSeparated: Bool

    init(_ text: some StringProtocol) {
        let prefix = Self.tokenize(text)
        tokens = prefix.tokens
        firstWordSeparated = prefix.firstWordSeparated
    }

    /// Shell 的 `select 名称 [in 列表]; do`，不能当作以分号结尾的 SELECT 表达式。
    /// `do` 也常写在下一行，前面没有分号；合法的 SQL 中，选择列表后面不会直接接 `do`。
    var isShellSelect: Bool {
        guard tokens.count > 2, tokens[0] == .word("select"), tokens[1].isIdentifier else { return false }
        var index = 2
        if tokens[index] == .word("in") {
            // `IN (…)` 是 SQL 的表达式
            guard index + 1 < tokens.count, tokens[index + 1] != .symbol("(") else { return false }
            index += 1
            while index < tokens.count, tokens[index] != .symbol(";"), tokens[index] != .word("do") { index += 1 }
        }
        if index < tokens.count, tokens[index] == .symbol(";") { index += 1 }
        return index < tokens.count && tokens[index] == .word("do")
    }

    var isSQL: Bool {
        guard !isShellSelect else { return false }
        var cursor = Cursor(tokens: tokens)
        guard let first = cursor.takeWord() else { return false }
        switch first {
        case "select":
            return isSelect
        case "insert":
            guard cursor.consumeConflictAction() else { return false }
            return cursor.consumeWord("into")
        case "update":
            guard cursor.consumeConflictAction(), cursor.consumeQualifiedIdentifier() else { return false }
            if cursor.consumeWord("as") {
                guard cursor.consumeIdentifier() else { return false }
            } else if cursor.current != .word("set") {
                guard cursor.consumeIdentifier() else { return false }
            }
            return cursor.consumeWord("set")
        case "delete":
            return cursor.consumeWord("from")
        case "create":
            if cursor.consumeWord("or"), !cursor.consumeWord("replace") { return false }
            while cursor.consumeWord(in: ["temp", "temporary", "unique", "virtual"]) {}
            return cursor.consumeWord(in: Self.objectKinds)
        case "drop", "alter":
            return cursor.consumeWord(in: Self.objectKinds)
        case "with":
            _ = cursor.consumeWord("recursive")
            guard cursor.consumeIdentifier() else { return false }
            if cursor.consumeSymbol("(") {
                guard cursor.consumeIdentifier() else { return false }
                while cursor.consumeSymbol(",") {
                    guard cursor.consumeIdentifier() else { return false }
                }
                guard cursor.consumeSymbol(")") else { return false }
            }
            guard cursor.consumeWord("as") else { return false }
            if cursor.consumeWord("not") {
                guard cursor.consumeWord("materialized") else { return false }
            } else {
                _ = cursor.consumeWord("materialized")
            }
            return cursor.consumeSymbol("(")
        case "explain":
            if cursor.consumeWord("query") {
                guard cursor.consumeWord("plan") else { return false }
            } else {
                _ = cursor.consumeWord("analyze")
            }
            return cursor.consumeWord(in: ["select", "insert", "update", "delete", "with"])
        default:
            return false
        }
    }

    private static let objectKinds: Set<String> = ["table", "index", "view", "trigger", "database", "schema"]
    private static let statementWords: Set<String> = [
        "select", "insert", "update", "delete", "create", "drop", "alter", "with", "explain",
    ]

    private var isSelect: Bool {
        // 保留原有的关键字分隔要求，不能把 select(...) 这样的普通函数调用新增识别为 SQL。
        guard firstWordSeparated else { return false }
        let end = tokens.firstIndex(of: .symbol(";")) ?? tokens.endIndex
        guard end > 1 else { return false }
        // C 的 select(..., &readfds, ...) 使用取地址参数；SQL 的 flags & mask 是二元运算，仍然保留。
        for index in 1..<end where tokens[index] == .symbol("&") {
            if index == 1 || tokens[index - 1] == .symbol("(") || tokens[index - 1] == .symbol(",") {
                return false
            }
        }
        return tokens[1..<end].contains(.word("from")) || end < tokens.endIndex
    }

    private struct Cursor {
        let tokens: [Token]
        var position = 0
        var current: Token? { position < tokens.count ? tokens[position] : nil }

        mutating func takeWord() -> String? {
            guard case .word(let word) = current else { return nil }
            position += 1
            return word
        }

        mutating func consumeWord(_ word: String) -> Bool {
            guard current == .word(word) else { return false }
            position += 1
            return true
        }

        mutating func consumeWord(in words: Set<String>) -> Bool {
            guard case .word(let word) = current, words.contains(word) else { return false }
            position += 1
            return true
        }

        mutating func consumeSymbol(_ symbol: Character) -> Bool {
            guard current == .symbol(symbol) else { return false }
            position += 1
            return true
        }

        mutating func consumeIdentifier() -> Bool {
            guard current?.isIdentifier == true else { return false }
            position += 1
            return true
        }

        mutating func consumeQualifiedIdentifier() -> Bool {
            guard consumeIdentifier() else { return false }
            while consumeSymbol(".") {
                guard consumeIdentifier() else { return false }
            }
            return true
        }

        mutating func consumeConflictAction() -> Bool {
            guard consumeWord("or") else { return true }
            return consumeWord(in: ["rollback", "abort", "replace", "fail", "ignore"])
        }
    }

    private static func tokenize(_ text: some StringProtocol) -> (tokens: [Token], firstWordSeparated: Bool) {
        let end = text.endIndex
        var position = text.startIndex
        var result: [Token] = []
        var firstWordSeparated = false

        while position < end {
            let current = text[position]
            let nextIndex = text.index(after: position)
            if current.isWhitespace {
                position = nextIndex
            } else if current == "-", nextIndex < end, text[nextIndex] == "-" {
                position = text.index(after: nextIndex)
                while position < end, !text[position].isNewline {
                    position = text.index(after: position)
                }
            } else if current == "/", nextIndex < end, text[nextIndex] == "*" {
                position = text.index(after: nextIndex)
                while position < end {
                    let after = text.index(after: position)
                    if text[position] == "*", after < end, text[after] == "/" {
                        position = text.index(after: after)
                        break
                    }
                    position = after
                }
            } else if current == "'" || current == "\"" || current == "`" || current == "[" {
                let closing: Character = current == "[" ? "]" : current
                position = nextIndex
                var closed = false
                while position < end {
                    if text[position] == closing {
                        position = text.index(after: position)
                        if position < end, text[position] == closing {
                            position = text.index(after: position)
                            continue
                        }
                        closed = true
                        break
                    }
                    position = text.index(after: position)
                }
                result.append(closed ? (current == "'" ? .literal : .identifier) : .symbol(current))
            } else if isWordCharacter(current) {
                let start = position
                position = nextIndex
                while position < end, isWordCharacter(text[position]) {
                    position = text.index(after: position)
                }
                if result.isEmpty {
                    if position == end {
                        firstWordSeparated = true
                    } else {
                        let boundary = text[position]
                        let afterBoundary = text.index(after: position)
                        firstWordSeparated =
                            boundary.isWhitespace
                            || (afterBoundary < end
                                && ((boundary == "/" && text[afterBoundary] == "*")
                                    || (boundary == "-" && text[afterBoundary] == "-")))
                    }
                }
                result.append(.word(text[start..<position].lowercased()))
            } else {
                result.append(.symbol(current))
                position = nextIndex
            }
            // 大多数条目不是 SQL，读到第一个词就可以结束，不必再扫描整个样本。
            if result.count == 1 {
                guard case .word(let word) = result[0], statementWords.contains(word) else {
                    return (result, firstWordSeparated)
                }
            }
        }
        return (result, firstWordSeparated)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }
}
