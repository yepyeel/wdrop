import Testing

@testable import Core

/// CB-27：大预览中代码的语法高亮。
struct CodeSyntaxTests {
    private func tokens(_ text: String, _ language: CodeSyntax.Language) -> [String] {
        CodeSyntax.tokens(in: text, language: language).map { "\($0.kind):\(text[$0.range])" }
    }

    // MARK: - 是不是代码

    @Test(arguments: [
        ("func greet(_ name: String) -> String {\n    return \"Hi \\(name)\"\n}", CodeSyntax.Language.cFamily),
        ("const total = items.reduce((a, b) => a + b, 0);\nconsole.log(total);", .cFamily),
        ("#include <stdio.h>\nint main(void) {\n    printf(\"hi\");\n}", .cFamily),
        ("def greet(name):\n    # say hi\n    return f\"Hi {name}\"", .script),
        ("#!/bin/zsh\nset -euo pipefail\necho \"done\"", .script),
        ("git status", .script),
        ("brew install swift-format", .script),
        ("SELECT id, name\nFROM users\nWHERE age > 18;", .sql),
        ("SELECT 1;", .sql),
        ("INSERT OR REPLACE INTO t (a) VALUES (1);", .sql),
        ("update users set name = 'a' where id = 2;", .sql),
        ("DELETE FROM users WHERE id = 1;", .sql),
        ("CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY);", .sql),
        ("DROP INDEX item_on_createdAt;", .sql),
        ("WITH recent (id) AS (SELECT id FROM item)\nSELECT * FROM recent;", .sql),
        ("EXPLAIN QUERY PLAN SELECT * FROM item;", .sql),
        // 以 SQL 的词开头、后面出现 from、set，但不是 SQL 语句
        ("delete ptr;\nstd::set<int> values;", .cFamily),
        ("with open(path) as f:\n    from json import load\n    data = load(f)", .script),
        ("{\"name\": \"wdrop\", \"version\": 1}", .json),
        ("<div class=\"card\">\n  <p>Hi</p>\n</div>", .markup),
    ])
    func recognizesCode(_ text: String, _ language: CodeSyntax.Language) {
        #expect(CodeSyntax.language(of: text) == language)
    }

    /// CB-27：Shell 循环和 C 函数调用不能仅因 select、分号被当作 SQL。
    @Test(arguments: [
        (
            "select item in one two; do\n    # choose one\n    echo \"$item\"\n    break\ndone",
            CodeSyntax.Language.script
        ),
        ("select item in one two; do echo \"$item\"; break; done", .script),
        ("select item; do echo \"$item\"; break; done", .script),
        ("select (nfds, &readfds, NULL, NULL, NULL);\n// next operation", .cFamily),
        ("select(nfds, readfds, NULL, NULL, NULL);\n// next operation", .cFamily),
    ])
    func selectDoesNotChangeOtherLanguages(_ text: String, _ expected: CodeSyntax.Language) throws {
        for known in [false, true] {
            let language = try #require(CodeSyntax.language(of: text, isKnownCode: known))
            #expect(language == expected)
            if text.contains("# choose one") {
                #expect(tokens(text, language).contains("comment:# choose one"))
                #expect(tokens(text, language).contains("keyword:done"))
            }
            if text.contains("// next operation") {
                #expect(tokens(text, language).contains("comment:// next operation"))
            }
        }
    }

    /// CB-27：Shell 的 select 把 do 写在下一行（前面没有分号）同样不是 SQL；
    /// Shell 脚本分类为「代码」「配置命令」时最常遇到。
    @Test(arguments: [
        "select opt in start stop\ndo\n  # choose one\n  case $opt in\n    start) echo \"starting\";;\n"
            + "    stop) break;;\n  esac\ndone",
        "select opt in start stop\r\ndo\r\n  # choose one\r\n  echo \"$opt\"; break\r\ndone",
        "select opt\ndo\n  # choose one\n  break\ndone",
    ])
    func shellSelectWithDoOnTheNextLine(_ text: String) {
        #expect(CodeSyntax.language(of: text, isKnownCode: true) == .script)
        let found = tokens(text, .script)
        #expect(found.contains("comment:# choose one"))
        #expect(found.contains("keyword:do") && found.contains("keyword:done"))
    }

    /// 收紧 SELECT 时仍保留合法的括号、IN 和按位与表达式，字符串里的 Shell 写法不影响判断。
    @Test(arguments: [
        "SELECT current_date;",
        "SELECT id IN recent FROM users;",
        "SELECT (1);",
        "SELECT (flags & 3) FROM users;",
        "SELECT id IN (1, 2) FROM users;",
        "SELECT 'select item in one two; do' FROM users;",
        "SELECT '/* not a comment */; -- from';",
        "SELECT (SELECT max(id) FROM users);",
        "SELECT /* hint */ 1;",
    ])
    func selectExpressionsRemainSQL(_ text: String) {
        #expect(CodeSyntax.language(of: text) == .sql)
        #expect(CodeSyntax.language(of: text, isKnownCode: true) == .sql)
    }

    /// CB-27：表名可以带引号、限定名、别名，注释与空白一样分隔 SQL 关键字。
    @Test(arguments: [
        "UPDATE users AS u SET name = 'Ada' WHERE u.id = 1;",
        "UPDATE users u SET name = 'Ada' WHERE u.id = 1;",
        "UPDATE \"user profiles\" SET name = 'Ada';",
        "UPDATE \"user \"\"profiles\"\"\" SET name = 'Ada';",
        "UPDATE `user profiles` SET name = 'Ada';",
        "UPDATE [user profiles] SET name = 'Ada';",
        "UPDATE \"main\".\"user profiles\" AS \"u p\" SET name = 'Ada';",
        "UPDATE users /* select target */ SET name = 'Ada';",
        "UPDATE users /* target */ AS /* alias */ u -- assignment follows\nSET name = 'Ada';",
        "UPDATE OR IGNORE users AS u SET name = 'Ada';",
    ])
    func updateNamesAndAliases(_ text: String) throws {
        for known in [false, true] {
            let language = try #require(CodeSyntax.language(of: text, isKnownCode: known))
            #expect(language == .sql)
            let found = tokens(text, language)
            #expect(found.contains("keyword:UPDATE"))
            #expect(found.contains("keyword:SET"))
        }
    }

    /// CB-27：WITH 的查询名和列名使用同样的引用标识符规则。
    @Test(arguments: [
        "WITH \"recent\" AS (SELECT id FROM users) SELECT * FROM \"recent\";",
        "WITH `recent users` AS (SELECT id FROM users) SELECT * FROM `recent users`;",
        "WITH [recent users] AS (SELECT id FROM users) SELECT * FROM [recent users];",
        "WITH \"recent \"\"users\"\"\" AS (SELECT id FROM users) SELECT 1;",
        "WITH \"recent\" (\"user id\", name) AS (SELECT id, name FROM users) SELECT * FROM \"recent\";",
        "WITH RECURSIVE \"recent\" AS NOT MATERIALIZED (SELECT id FROM users) SELECT * FROM \"recent\";",
        "WITH /* query */ \"recent\" /* columns */ (id) AS /* body */ (SELECT id FROM users) SELECT 1;",
    ])
    func quotedCommonTableExpressions(_ text: String) throws {
        for known in [false, true] {
            let language = try #require(CodeSyntax.language(of: text, isKnownCode: known))
            #expect(language == .sql)
            let found = tokens(text, language)
            for word in ["WITH", "AS", "SELECT", "FROM"] {
                #expect(found.contains("keyword:\(word)"))
            }
        }
    }

    /// 普通的文字不当作代码：中文、英文段落、聊天、Markdown 笔记、只有括号结尾的一行。
    @Test(arguments: [
        "明天下午三点开会，讨论第四季度预算。\n请大家提前准备材料。",
        "The quick brown fox jumps over the lazy dog. It was a sunny day.",
        "let me know :)",
        "try again tomorrow",
        "select a value from this list",
        "周三开会（302 室）",
        "# 购物清单\n\n- 牛奶\n- 面包\n- 鸡蛋",
        "Meeting at 3pm (room 2)",
        "",
    ])
    func ignoresProse(_ text: String) {
        #expect(CodeSyntax.language(of: text) == nil)
    }

    /// CB-27：SQL 先跳过开头的注释，也保留块注释后同一行的语句。
    @Test(
        arguments: [
            "-- user query\n",
            "--first\n--second\n",
            "/* user query */\n",
            "/* user query */ ",
            "/* user\nquery */\n",
            "/* first */ /* second */\n-- user query\n",
            "-- user query\r\n/* more details */\r\n",
            "/*\nThis query reads users.\nOnly active users are included.\nThe identifier is returned.\n"
                + "Results are used in a report.\nNo rows are modified.\nRun against the local database.\n*/\n",
        ], [false, true])
    func sqlAfterLeadingComments(_ prefix: String, _ isKnownCode: Bool) throws {
        let text = prefix + "SELECT id FROM users WHERE active = true;"
        let language = try #require(CodeSyntax.language(of: text, isKnownCode: isKnownCode))
        #expect(language == .sql)
        let keywords = CodeSyntax.tokens(in: text, language: language)
            .filter { $0.kind == .keyword }.map { String(text[$0.range]) }
        #expect(keywords == ["SELECT", "FROM", "WHERE", "true"])
    }

    @Test(arguments: [
        "/* SELECT id FROM users */\nlet value = 1;",
        "-- SELECT id FROM users\nconst value = 1;",
        "/* unclosed comment\nSELECT id FROM users;",
        "-- SELECT id FROM users",
    ])
    func sqlInsideLeadingCommentsDoesNotDetermineLanguage(_ text: String) {
        #expect(CodeSyntax.language(of: text, isKnownCode: true) != .sql)
    }

    /// 已经知道是代码（分类为「代码」「配置命令」）时，只判断属于哪一类。
    @Test func knownCodeOnlyPicksTheFamily() {
        #expect(CodeSyntax.language(of: "hello world", isKnownCode: true) == .cFamily)
        #expect(CodeSyntax.language(of: "# comment\nfoo bar", isKnownCode: true) == .script)
        #expect(CodeSyntax.language(of: "   ", isKnownCode: true) == nil)
    }

    // MARK: - 着色

    @Test func cFamily() {
        let text = """
            @MainActor func load() -> Int { // 读取
                let url = "http://a.b/\\"c\\"" /* 注释 */
                return 1_000 + 0xFF + 1.5e3 + items.default.count
            }
            """
        #expect(
            tokens(text, .cFamily) == [
                "keyword:@MainActor", "keyword:func", "comment:// 读取", "keyword:let", #"string:"http://a.b/\"c\"""#,
                "comment:/* 注释 */", "keyword:return", "number:1_000", "number:0xFF", "number:1.5e3",
            ])
    }

    /// `1..<5` 的点不是小数点；Rust 的 'a、英文的撇号到行尾都没有结束，不当作字符串。
    @Test func numbersAndUnclosedQuotes() {
        #expect(tokens("for i in 1..<5 {}", .cFamily) == ["keyword:for", "keyword:in", "number:1", "number:5"])
        #expect(tokens("fn f<'a>(x: &str) {}", .cFamily) == ["keyword:fn"])
        #expect(tokens("x = 1 # it's fine", .script) == ["number:1", "comment:# it's fine"])
        #expect(tokens("print(it's)", .script) == [])
        #expect(tokens("let s = `多行\n模板`", .cFamily) == ["keyword:let", "string:`多行\n模板`"])
    }

    @Test func script() {
        let text = """
            def f(x):  # 注释
                \"\"\"多行
                说明\"\"\"
                return None if x else "无"
            echo $# a#b
            """
        #expect(
            tokens(text, .script) == [
                "keyword:def", "comment:# 注释", "string:\"\"\"多行\n    说明\"\"\"", "keyword:return", "keyword:None",
                "keyword:if", "keyword:else", "string:\"无\"",
            ])
    }

    /// CB-27：每一行的行首都可开始注释，注释里的关键字和数字不单独着色。
    @Test(arguments: ["\n", "\r\n", "\r"])
    func scriptCommentsAtLineStarts(_ newline: String) {
        let text = ["import os", "# return 42", "# None", "x = 1", "\t# True", "echo $# a#b"]
            .joined(separator: newline)
        #expect(
            tokens(text, .script) == [
                "keyword:import", "comment:# return 42", "comment:# None", "number:1", "comment:# True",
            ])
    }

    @Test func sql() {
        #expect(
            tokens("select * from t where name = 'O''Brien' -- 用户\nLIMIT 10", .sql) == [
                "keyword:select", "keyword:from", "keyword:where", "string:'O''Brien'", "comment:-- 用户",
                "keyword:LIMIT", "number:10",
            ])
    }

    @Test func json() {
        #expect(
            tokens(#"{"名称": "wdrop", "n": -1.5, "ok": true, "x": null}"#, .json) == [
                #"attribute:"名称""#, #"string:"wdrop""#, #"attribute:"n""#, "number:1.5", #"attribute:"ok""#,
                "keyword:true", #"attribute:"x""#, "keyword:null",
            ])
    }

    @Test func markup() {
        #expect(
            tokens(#"<!-- 注释 --><a href="/x" data-id='1'>链接</a><br/>"#, .markup) == [
                "comment:<!-- 注释 -->", "tag:<a", "attribute:href", #"string:"/x""#, "attribute:data-id",
                "string:'1'", "tag:>", "tag:</a", "tag:>", "tag:<br", "tag:/>",
            ])
    }

    /// 偏移量换算成字符位置时不受前面的中文和 emoji 影响。
    @Test func rangesSurviveMultibyteText() {
        let text = "// 👋 你好\nlet 名字 = \"世界\""
        let found = CodeSyntax.tokens(in: text, language: .cFamily)
        #expect(found.map { String(text[$0.range]) } == ["// 👋 你好", "let", "\"世界\""])
    }
}
