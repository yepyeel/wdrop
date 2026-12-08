import Foundation
import GRDB
import Testing

/// 技术验证 V-5：10 万条数据下的搜索速度（SE-01、SE-05）。
///
/// 生成数据需要一段时间，默认跳过。运行方法：
/// `WDROP_BENCHMARK=1 swift test -c release --filter SearchBenchmark`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WDROP_BENCHMARK"] != nil, "设置 WDROP_BENCHMARK=1 才运行"))
struct SearchBenchmark {
    static let itemCount = 100_000
    static let pageSize = 50
    static let warmRuns = 10

    static let queries = [
        "会", "会议", "会议纪", "会议纪要", "的", "龘", "发票", "微信", "ab", "Qz",
        "报销单", "http", "invoice", "project plan", "会议 纪要", "IMG_2025", "138", "不存在的词语",
        // 极常见的 3 字词：给全部匹配打分最慢的情况
        "the", "com", "我们的",
    ]

    @Test func searchPerformance() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "wdrop-search-benchmark-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "db.sqlite").path(percentEncoded: false)

        let version = try DatabaseQueue().read { try String.fetchOne($0, sql: "SELECT sqlite_version()") } ?? "-"
        var report = ["SQLite \(version)"]
        report += try Self.build(at: path)

        // SE-01：每组查询独立建池，首次使用空的 SQLite 页缓存，重复计时复用同一个 reader。
        // 系统的文件缓存仍然是热的。
        var configuration = Configuration()
        configuration.maximumReaderCount = 1
        report.append("")
        report.append("| 搜索词 | 方式 | 匹配 | 首次 | 热·中位 | 热·最大 |")
        report.append("|---|---|---:|---:|---:|---:|")
        for query in Self.queries {
            for strategy in SearchQuery.Strategy.allCases {
                guard let search = SearchQuery(query, strategy: strategy, limit: Self.pageSize) else { continue }
                let pool = try DatabasePool(path: path, configuration: configuration)
                defer { try? pool.close() }
                var times: [Duration] = []
                var rowCounts: [Int] = []
                for _ in 0...Self.warmRuns {
                    let start = ContinuousClock.now
                    let rows = try pool.read { try search.fetch($0) }
                    times.append(ContinuousClock.now - start)
                    rowCounts.append(rows.count)
                }
                // 计数放在全部计时之后，避免预热首次查询或影响重复查询的缓存状态。
                let total = try pool.read { try search.count($0) }
                for count in rowCounts {
                    #expect(count == min(total, Self.pageSize, SearchQuery.candidateLimit))
                }
                let first = times.removeFirst()
                times.sort()
                report.append(
                    "| \(query) | \(search.description) | \(total) | \(Self.ms(first)) "
                        + "| \(Self.ms(times[times.count / 2])) | \(Self.ms(times.last!)) |")
            }
        }
        print(report.joined(separator: "\n"))
    }

    // MARK: - 建库

    /// 表结构是 M0.3 的雏形：条目表加外部内容的全文索引表，索引不重复保存文字。
    private static func build(at path: String) throws -> [String] {
        let queue = try DatabaseQueue(path: path)
        try queue.inDatabase { try $0.execute(sql: "PRAGMA journal_mode = WAL") }
        try queue.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE item (
                        id INTEGER PRIMARY KEY,
                        kind TEXT NOT NULL,
                        title TEXT NOT NULL,
                        searchText TEXT NOT NULL,
                        appName TEXT NOT NULL,
                        createdAt REAL NOT NULL,
                        deletedAt REAL
                    );
                    CREATE INDEX item_on_createdAt ON item(createdAt);
                    CREATE VIRTUAL TABLE item_fts USING fts5(
                        title, searchText, appName, content='item', content_rowid='id', tokenize='trigram'
                    );
                    """)
        }

        var generator = ItemGenerator()
        var characters = 0
        let start = ContinuousClock.now
        try queue.write { db in
            let statement = try db.makeStatement(
                sql: "INSERT INTO item (kind, title, searchText, appName, createdAt) VALUES (?, ?, ?, ?, ?)")
            for index in 0..<itemCount {
                let item = generator.next()
                characters += item.title.count + item.searchText.count
                // 两年内均匀分布，按时间顺序写入
                let createdAt = 1_727_000_000 + Double(index) * (2 * 365 * 86_400) / Double(itemCount)
                try statement.execute(arguments: [item.kind, item.title, item.searchText, item.appName, createdAt])
            }
        }
        let insertTime = ContinuousClock.now - start
        let indexStart = ContinuousClock.now
        try queue.write { try $0.execute(sql: "INSERT INTO item_fts(item_fts) VALUES ('rebuild')") }
        let indexTime = ContinuousClock.now - indexStart

        // 剪贴板捕获时逐条写入：条目和索引一起更新的耗时（PRD-00 §13：复制后 1 s 内出现在历史中）
        let singleInsertTime = try queue.write { db -> Duration in
            let start = ContinuousClock.now
            for _ in 0..<100 {
                let item = generator.next(length: 2_000)
                try db.execute(
                    sql: "INSERT INTO item (kind, title, searchText, appName, createdAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [item.kind, item.title, item.searchText, item.appName, 1_800_000_000])
                try db.execute(
                    sql: "INSERT INTO item_fts(rowid, title, searchText, appName) VALUES (?, ?, ?, ?)",
                    arguments: [db.lastInsertedRowID, item.title, item.searchText, item.appName])
            }
            return (ContinuousClock.now - start) / 100
        }
        try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        // 各个表和索引占用的空间。系统的 SQLite 没有 dbstat 时跳过
        let tableSizes =
            (try? queue.read { db in
                try Row.fetchAll(
                    db, sql: "SELECT name, SUM(pgsize) AS size FROM dbstat GROUP BY name ORDER BY size DESC LIMIT 5")
            }) ?? []
        try queue.close()

        let size = try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int ?? 0
        let breakdown = tableSizes.map { "\($0["name"] as String) \(($0["size"] as Int) / 1_048_576) MB" }
        return [
            "条目 \(itemCount)，文字共 \(characters / 10_000) 万字，平均每条 \(characters / itemCount) 字",
            "写入条目 \(ms(insertTime))，建全文索引 \(ms(indexTime))；逐条写入一条 2,000 字的条目（含索引）\(ms(singleInsertTime))",
            "数据库文件 \(size / 1_048_576) MB：\(breakdown.joined(separator: "，"))",
        ]
    }

    private static func ms(_ duration: Duration) -> String {
        duration.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1)))
    }
}

// MARK: - 搜索

/// SE-05 的雏形：3 个字以上的词用 trigram 全文索引，1–2 个字的词用子串匹配。
/// 多个词之间是「且」的关系；同时有长词和短词时，先用全文索引找出候选，再按短词过滤。
struct SearchQuery: CustomStringConvertible {
    /// 同一个搜索词的几种查法，用来比较速度。
    enum Strategy: CaseIterable {
        /// 全文索引，按相关度排序，越新的条目权重越高（SE-04）。要给全部匹配的条目打分。
        case relevance
        /// 同上，但只给最新的若干条匹配打分，耗时有上限。
        case boundedRelevance
        /// 全文索引，按时间倒序。
        case recent
        /// 只有短词：LIKE 子串匹配，英文不区分大小写。
        case like
        /// 只有短词：instr 子串匹配，区分大小写，适合中文。
        case instr
    }

    /// `boundedRelevance` 最多给多少条匹配打分。
    static let candidateLimit = 2_000

    let strategy: Strategy
    let limit: Int
    private let ftsPattern: String?
    private let shortTerms: [String]

    /// 策略不适用于这个搜索词时返回 nil：有长词时用全文索引的策略，只有短词时用子串匹配的策略。
    init?(_ query: String, strategy: Strategy, limit: Int) {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let longTerms = terms.filter { $0.count >= 3 }
        let usesFullText = [.relevance, .boundedRelevance, .recent].contains(strategy)
        guard usesFullText == !longTerms.isEmpty else { return nil }
        self.strategy = strategy
        self.limit = limit
        ftsPattern =
            longTerms.isEmpty
            ? nil
            : longTerms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
        shortTerms = terms.filter { $0.count < 3 }
    }

    var description: String {
        switch strategy {
        case .relevance: "全文·相关度"
        case .boundedRelevance: "全文·相关度（最近 \(Self.candidateLimit) 条）"
        case .recent: "全文·时间"
        case .like: "子串 LIKE·时间"
        case .instr: "子串 instr·时间"
        }
    }

    private static let columns = ["item.title", "item.searchText", "item.appName"]

    /// 每个短词在任意一列中出现。
    private var shortTermCondition: (sql: String, arguments: [String]) {
        var conditions: [String] = []
        var arguments: [String] = []
        for term in shortTerms {
            if strategy == .instr {
                conditions.append("(" + Self.columns.map { "instr(\($0), ?) > 0" }.joined(separator: " OR ") + ")")
                arguments += Array(repeating: term, count: Self.columns.count)
            } else {
                let pattern =
                    "%"
                    + term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_") + "%"
                conditions.append("(" + Self.columns.map { "\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ") + ")")
                arguments += Array(repeating: pattern, count: Self.columns.count)
            }
        }
        return (conditions.joined(separator: " AND "), arguments)
    }

    /// FROM 和 WHERE 部分，以及对应的参数。
    private var source: (sql: String, arguments: StatementArguments) {
        var conditions = ["item.deletedAt IS NULL"]
        var arguments: [String] = []
        let from: String
        switch strategy {
        case .boundedRelevance:
            from = """
                (SELECT rowid, bm25(item_fts, 5.0, 1.0, 1.0) AS score FROM item_fts WHERE item_fts MATCH ? \
                ORDER BY rowid DESC LIMIT \(Self.candidateLimit)) AS candidate JOIN item ON item.id = candidate.rowid
                """
            arguments.append(ftsPattern!)
        case .relevance, .recent:
            from = "item_fts JOIN item ON item.id = item_fts.rowid"
            conditions.append("item_fts MATCH ?")
            arguments.append(ftsPattern!)
        case .like, .instr:
            from = "item"
        }
        if !shortTerms.isEmpty {
            let condition = shortTermCondition
            conditions.append(condition.sql)
            arguments += condition.arguments
        }
        return ("FROM \(from) WHERE \(conditions.joined(separator: " AND "))", StatementArguments(arguments))
    }

    /// bm25 越小越相关（负数）；除以随时间增大的系数，30 天前的条目权重减半。
    private static func recencyWeighted(_ score: String) -> String {
        "\(score) / (1.0 + (2000000000 - item.createdAt) / 2592000.0)"
    }

    func fetch(_ db: Database) throws -> [Row] {
        let orderBy =
            switch strategy {
            case .relevance: Self.recencyWeighted("bm25(item_fts, 5.0, 1.0, 1.0)")
            case .boundedRelevance: Self.recencyWeighted("candidate.score")
            // 条目按时间顺序写入，rowid 倒序就是时间倒序，全文索引可以直接按 rowid 倒序输出
            case .recent: "item_fts.rowid DESC"
            case .like, .instr: "item.createdAt DESC"
            }
        let source = source
        return try Row.fetchAll(
            db.cachedStatement(sql: "SELECT item.id, item.title \(source.sql) ORDER BY \(orderBy) LIMIT \(limit)"),
            arguments: source.arguments)
    }

    func count(_ db: Database) throws -> Int {
        let source = source
        return try Int.fetchOne(db, sql: "SELECT count(*) \(source.sql)", arguments: source.arguments) ?? 0
    }
}

// MARK: - 模拟数据

/// 生成模拟条目：中英文混合的剪贴板文字、链接、文件、截图。词频按 Zipf 分布，接近真实文字。
/// 用固定的随机种子，每次生成的数据相同。
struct ItemGenerator {
    struct Item {
        let kind: String
        let title: String
        let searchText: String
        let appName: String
    }

    private var random = SplitMix64(seed: 20_261_028)
    private let chinese = ZipfVocabulary(
        """
        的 了 是 在 我 有 和 就 不 人 都 一个 上 也 很 到 说 要 去 你 会 着 没有 看 好 自己 这 那 他 她 我们 你们 他们 \
        什么 可以 这个 那个 因为 所以 但是 如果 已经 还是 时候 现在 今天 明天 昨天 下午 上午 晚上 周一 周五 \
        会议 项目 计划 文件 需求 问题 确认 收到 谢谢 好的 处理 一下 看看 安排 时间 进度 方案 设计 文档 截图 \
        发票 报销 合同 客户 订单 付款 金额 预算 审批 流程 版本 更新 发布 测试 修复 功能 页面 接口 数据 用户 \
        账号 密码 登录 产品 运营 市场 销售 财务 团队 同事 经理 负责人 日期 目标 结果 总结 报告 周报 纪要 \
        公司 部门 办公室 北京 上海 深圳 杭州 广州 成都 酒店 机票 行程 出差 餐厅 外卖 咖啡 电影 音乐 视频 \
        文章 新闻 教程 学习 课程 笔记 想法 草稿 提醒 待办 清单 购物 价格 优惠 退款 商品 型号 颜色 消息 \
        回复 没问题 麻烦 帮忙 尽快 马上 稍后 注意 重要 紧急 附件 下载 上传 安装 软件 应用 系统 设置 权限 \
        隐私 安全 网络 手机 电脑 屏幕 键盘 打印 扫描 签字 盖章 原件 身份证 账户 转账 工资 社保 房租 物业 \
        搬家 医院 体检 健康 运动 天气 周末 假期 生日 礼物 朋友 家人 孩子 学校 老师 报销单 会议室 服务器 \
        数据库 供应商 快递 物流 季度 年度 火车票 签证 护照 评价 售后 尺寸 群聊 灵感 备忘 考试 作业 公积金
        """)
    private let english = ZipfVocabulary(
        """
        the of and to a in is it you that was for on are with as be at have this from or by but what some we \
        can out other all there when up use your how said an each which do their time if will way about many \
        then them would like so these make see has look more day could go come did no most people my over \
        know than first who may down been now find meeting project plan notes design review update release \
        version build test bug fix feature page api data server user account login product market sales \
        finance team report weekly quarter company office travel hotel flight ticket booking order shipping \
        payment amount budget approval process document file screenshot image photo link address phone email \
        customer client vendor contract draft final copy share download upload install app settings privacy \
        security network laptop screen keyboard print scan receipt price discount refund rating item size color \
        message reply confirm thanks please today tomorrow morning afternoon monday friday weekend holiday \
        birthday friend family school course lesson exam idea reminder todo list shopping invoice
        """)
    private let appNames = [
        "微信", "企业微信", "Safari", "Chrome", "Finder", "备忘录", "Xcode", "Visual Studio Code", "Slack", "飞书",
        "钉钉", "Notion", "邮件", "预览", "终端",
    ]
    private let fileExtensions = ["pdf", "docx", "xlsx", "pptx", "png", "jpg", "zip", "dmg", "key", "txt", "md"]

    mutating func next(length: Int? = nil) -> Item {
        let appName = appNames[Int(random.zipf(appNames.count))]
        if let length {
            let text = paragraph(length: length)
            return Item(kind: "text", title: firstLine(text), searchText: text, appName: appName)
        }
        switch random.next(upperBound: 100) {
        case 0..<50:
            let text = paragraph(length: textLength())
            return Item(kind: "text", title: firstLine(text), searchText: text, appName: appName)
        case 50..<65:
            let title = sentence(chinese: random.next(upperBound: 10) < 6, words: 4 + random.next(upperBound: 8))
            let url =
                "https://www.\(english.word(&random))\(random.next(upperBound: 500)).com/"
                + "\(english.word(&random))/\(random.next(upperBound: 1_000_000))"
            return Item(kind: "link", title: title, searchText: url, appName: appName)
        case 65..<90:
            let name: String
            if random.next(upperBound: 2) == 0 {
                name = "\(chinese.word(&random))\(chinese.word(&random))-v\(random.next(upperBound: 9))"
            } else {
                name = "\(english.word(&random).capitalized) \(english.word(&random)) \(random.next(upperBound: 2026))"
            }
            let title = "\(name).\(fileExtensions[random.next(upperBound: fileExtensions.count)])"
            // 文档的正文摘录
            let excerpt = random.next(upperBound: 10) < 4 ? paragraph(length: 200 + random.next(upperBound: 1_800)) : ""
            return Item(kind: "file", title: title, searchText: excerpt, appName: "Finder")
        default:
            let title =
                random.next(upperBound: 2) == 0
                ? "截屏2025-\(random.next(upperBound: 12) + 1)-\(random.next(upperBound: 28) + 1) "
                    + "\(random.next(upperBound: 24)).\(random.next(upperBound: 60)).png"
                : "IMG_\(2024 + random.next(upperBound: 3))\(1000 + random.next(upperBound: 9000)).jpg"
            // 图片中识别出的文字（SE-07）
            let ocr = random.next(upperBound: 2) == 0 ? paragraph(length: random.next(upperBound: 300)) : ""
            return Item(kind: "image", title: title, searchText: ocr, appName: appName)
        }
    }

    /// 剪贴板文字的长度：大多很短，少数是长段落。
    private mutating func textLength() -> Int {
        switch random.next(upperBound: 100) {
        case 0..<70: 10 + random.next(upperBound: 110)
        case 70..<92: 120 + random.next(upperBound: 880)
        default: 1_000 + random.next(upperBound: 3_000)
        }
    }

    private mutating func paragraph(length: Int) -> String {
        let isChinese = random.next(upperBound: 10) < 7
        var text = ""
        while text.count < length {
            text += sentence(chinese: isChinese, words: 4 + random.next(upperBound: 12))
            text += random.next(upperBound: 6) == 0 ? "\n" : (isChinese ? "" : " ")
        }
        return String(text.prefix(length))
    }

    private mutating func sentence(chinese isChinese: Bool, words count: Int) -> String {
        var words: [String] = []
        for _ in 0..<count {
            switch random.next(upperBound: 40) {
            case 0:
                words.append("1\(30 + random.next(upperBound: 60))\(10_000_000 + random.next(upperBound: 89_999_999))")
            case 1: words.append(String(random.next(upperBound: 100_000)))
            case 2: words.append(isChinese ? english.word(&random) : chinese.word(&random))
            default: words.append(isChinese ? chinese.word(&random) : english.word(&random))
            }
        }
        return isChinese ? words.joined() + "。" : words.joined(separator: " ").capitalized + "."
    }

    private func firstLine(_ text: String) -> String {
        String(text.prefix { $0 != "\n" }.prefix(60))
    }
}

/// 按 Zipf 分布抽词：排名第 r 的词出现的概率与 1/r 成正比。
struct ZipfVocabulary {
    private let words: [String]

    init(_ list: String) {
        words = list.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func word(_ random: inout SplitMix64) -> String {
        words[Int(random.zipf(words.count))]
    }
}

struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func next(upperBound: Int) -> Int {
        Int(next(upperBound: UInt64(upperBound)))
    }

    /// 0..<count 中的 Zipf 分布：用连续近似的反函数采样，不需要预先计算累积分布。
    mutating func zipf(_ count: Int) -> Int {
        let u = Double(next() >> 11) / Double(1 << 53)
        return min(count - 1, Int(exp(u * log(Double(count) + 1))) - 1)
    }
}
