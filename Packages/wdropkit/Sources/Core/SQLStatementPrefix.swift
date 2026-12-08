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
        let characters = Array(text)
        var position = 0
        var result: [Token] = []
        var firstWordSeparated = false
        while position < characters.count {
            let current = characters[position]
            if current.isWhitespace {
                position += 1
            } else if current == "-", position + 1 < characters.count, characters[position + 1] == "-" {
                while position < characters.count, !characters[position].isNewline { position += 1 }
            } else if current == "/", position + 1 < characters.count, characters[position + 1] == "*" {
                position += 2
                while position + 1 < characters.count,
                    !(characters[position] == "*" && characters[position + 1] == "/")
                {
                    position += 1
                }
                position = min(position + 2, characters.count)
            } else if ["'", "\"", "`", "["].contains(current) {
                let closing: Character = current == "[" ? "]" : current
                position += 1
                var closed = false
                while position < characters.count {
                    if characters[position] == closing {
                        position += 1
                        if position < characters.count, characters[position] == closing {
                            position += 1
                            continue
                        }
                        closed = true
                        break
                    }
                    position += 1
                }
                result.append(closed ? (current == "'" ? .literal : .identifier) : .symbol(current))
            } else if isWordCharacter(current) {
                let start = position
                while position < characters.count, isWordCharacter(characters[position]) { position += 1 }
                if result.isEmpty {
                    firstWordSeparated = position == characters.count || characters[position].isWhitespace
                    if position + 1 < characters.count {
                        firstWordSeparated =
                            firstWordSeparated
                            || (characters[position] == "/" && characters[position + 1] == "*")
                            || (characters[position] == "-" && characters[position + 1] == "-")
                    }
                }
                result.append(.word(String(characters[start..<position]).lowercased()))
            } else {
                result.append(.symbol(current))
                position += 1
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
