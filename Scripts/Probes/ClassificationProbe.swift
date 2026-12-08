import Classification
import Foundation

/// PRD-03 §3、§9：用真实的分类服务（TypeSafe Jev 或 OpenAI Decisions API，D-32）核对接口格式、
/// 中英文样本的准确率和置信度分布。只发送下面的虚构样本；API Key 从 wdrop 的钥匙串条目读取，不打印；
/// 模型和服务地址取 wdrop 设置中该服务的配置；不写 wdrop 的数据库。
@main
enum ClassificationProbe {
    struct Sample: Sendable {
        let language: String
        let expected: String
        let state: ClassificationState
    }

    struct Result: Codable, Sendable {
        let name: String
        let language: String
        let expected: String
        let choice: String?
        let confidence: Double?
        let model: String?
        let inputTokens: Int?
        let error: String?
    }

    /// 参数：`[--provider typeSafe|openAI] [结果.json]`，默认 TypeSafe Jev。
    static func main() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var provider = DecisionProvider.typeSafe
        if let index = arguments.firstIndex(of: "--provider"), index + 1 < arguments.count {
            guard let chosen = DecisionProvider(rawValue: arguments[index + 1]) else {
                print("不认识的服务：\(arguments[index + 1])，可选 typeSafe、openAI。")
                exit(1)
            }
            provider = chosen
            arguments.removeSubrange(index...(index + 1))
        }
        let name = provider == .typeSafe ? "TypeSafe Jev" : "OpenAI Decisions API"
        guard let key = APIKeyStore().key(for: provider), !key.isEmpty else {
            print("没有找到 \(name) 的 API Key：请先在 wdrop 设置 →「智能分类」中保存。")
            exit(1)
        }
        let settings = ClassificationPreferences(defaults: UserDefaults(suiteName: "com.yepyeel.wdrop") ?? .standard)
            .settings(for: provider)
        let configuration = ClassifierConfiguration(
            provider: provider, apiKey: key, model: settings.model,
            baseURL: settings.baseURL.isEmpty ? nil : URL(string: settings.baseURL))
        print(
            "向 \(name)（\(configuration.baseURL.host() ?? "")，\(configuration.model)）发送 \(samples.count + 1) 个请求，内容全部是虚构样本。\n"
        )

        try await printRawResponse(for: samples[0].state, configuration: configuration)
        let results = await classify(samples, with: DecisionClient(configuration: configuration))
        report(results)
        if let path = arguments.first {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(results).write(to: URL(filePath: path))
        }
    }

    private static let instructions = "A macOS user saved this item. Which category best describes its content?"

    /// 接口格式：按 PRD-03 §3.1、§5.3 自己组一个请求，打印原始响应，核对 `answers`、`model`、`usage` 的结构。
    private static func printRawResponse(
        for state: ClassificationState, configuration: ClassifierConfiguration
    ) async throws {
        let categories = configuration.categories
        let body: [String: Any]
        let path: String
        switch configuration.provider {
        case .typeSafe:
            path = "v1/systemone"
            body = [
                "model": configuration.model,
                "state": try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)),
                "questions": [
                    "category": [
                        "type": "choice", "instructions": instructions,
                        "criteria": Dictionary(uniqueKeysWithValues: categories.map { ($0.key, $0.description) }),
                    ]
                ],
            ]
        case .openAI:
            // `input` 是同样内容的 JSON 字符串，问题是数组，选项是 `{value, description}`
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            path = "decisions"
            body = [
                "model": configuration.model,
                "input": String(decoding: try encoder.encode(state), as: UTF8.self),
                "questions": [
                    [
                        "type": "choice", "name": "category", "instructions": instructions,
                        "choices": categories.map { ["value": $0.key, "description": $0.description] },
                    ]
                ],
            ]
        }
        var request = URLRequest(url: configuration.baseURL.appending(path: path))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data)
        let pretty = json.flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys])
        }
        print("原始响应（HTTP \(status)）：")
        print(String(decoding: pretty ?? data, as: UTF8.self))
        print()
    }

    /// 和 App 的分类队列一样，最多 4 个并发（PRD-03 §5.3）。
    private static func classify(_ samples: [Sample], with client: DecisionClient) async -> [Result] {
        var results: [Int: Result] = [:]
        await withTaskGroup(of: (Int, Result).self) { group in
            var next = 0
            func add() {
                guard next < samples.count else { return }
                let index = next
                next += 1
                group.addTask { (index, await classify(samples[index], with: client)) }
            }
            for _ in 0..<4 { add() }
            for await (index, result) in group {
                results[index] = result
                add()
            }
        }
        return samples.indices.compactMap { results[$0] }
    }

    private static func classify(_ sample: Sample, with client: DecisionClient) async -> Result {
        do {
            let decision = try await client.decide(sample.state)
            return Result(
                name: sample.state.name, language: sample.language, expected: sample.expected,
                choice: decision.choice, confidence: decision.confidence, model: decision.model,
                inputTokens: decision.inputTokens, error: nil)
        } catch {
            return Result(
                name: sample.state.name, language: sample.language, expected: sample.expected,
                choice: nil, confidence: nil, model: nil, inputTokens: nil, error: String(describing: error))
        }
    }

    private static func report(_ results: [Result]) {
        for result in results {
            let mark = result.choice == result.expected ? "✓" : "✗"
            let confidence = result.confidence.map { String(format: "%.2f", $0) } ?? "—"
            let answer = result.choice ?? "错误：\(result.error ?? "")"
            print("\(mark) \(result.language) \(confidence)  期望 \(result.expected) → \(answer)  [\(result.name)]")
        }
        let answered = results.filter { $0.choice != nil }
        func accuracy(_ subset: [Result]) -> String {
            let correct = subset.filter { $0.choice == $0.expected }.count
            return "\(correct)/\(subset.count)"
        }
        print(
            "\n准确率（只看最可能的选项）：全部 \(accuracy(answered))，中文 \(accuracy(answered.filter { $0.language == "zh" }))，英文 \(accuracy(answered.filter { $0.language == "en" }))"
        )
        print("请求失败：\(results.count - answered.count)")
        print("\n阈值  写入分类  其中正确  写错  低于阈值但最可能的选项正确")
        for threshold in [0.5, 0.6, 0.7, 0.8] {
            let written = answered.filter { ($0.confidence ?? 0) >= threshold }
            let below = answered.filter { ($0.confidence ?? 0) < threshold }
            let correct = written.filter { $0.choice == $0.expected }.count
            let suggestion = below.filter { $0.choice == $0.expected }.count
            print(
                String(
                    format: "%.1f   %4d      %4d      %3d   %d/%d", threshold, written.count, correct,
                    written.count - correct, suggestion, below.count))
        }
        let tokens = answered.compactMap(\.inputTokens)
        let models = Set(answered.compactMap(\.model)).sorted()
        print(
            "\n输入 tokens：合计 \(tokens.reduce(0, +))，平均 \(tokens.isEmpty ? 0 : tokens.reduce(0, +) / tokens.count)；"
                + "\(answered.count - tokens.count) 个响应没有用量；应答模型：\(models.joined(separator: "、"))")
    }

    // MARK: - 虚构样本

    private static func text(
        _ language: String, _ expected: String, _ text: String, app: String
    ) -> Sample {
        Sample(
            language: language, expected: expected,
            state: ClassificationState(
                name: String(text.prefix(40)), kind: "text", sizeBytes: Int64(text.utf8.count), sourceApp: app,
                textExcerpt: text))
    }

    private static func file(
        _ language: String, _ expected: String, _ name: String, kind: String, uti: String?, size: Int64,
        pages: Int? = nil, excerpt: String? = nil
    ) -> Sample {
        Sample(
            language: language, expected: expected,
            state: ClassificationState(
                name: name, kind: kind, uti: uti, sizeBytes: size, sourceApp: "Finder", pageCount: pages,
                textExcerpt: excerpt))
    }

    private static func link(
        _ language: String, _ expected: String, title: String, url: String, excerpt: String? = nil
    ) -> Sample {
        Sample(
            language: language, expected: expected,
            state: ClassificationState(
                name: title, kind: "link", sourceApp: "Safari", sourceURL: url, textExcerpt: excerpt ?? url))
    }

    static let samples: [Sample] = [
        file(
            "zh", "invoice_receipt", "2026-10 云服务账单.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 182_344, pages: 2,
            excerpt:
                "电子发票（普通发票） 发票号码：00000000 购买方：示例科技有限公司 项目名称：云服务器 计费周期 2026-10-01 至 2026-10-31 金额 ¥1,280.00 税额 ¥76.80 价税合计（大写）壹仟叁佰伍拾陆元捌角整"
        ),
        text(
            "en", "invoice_receipt",
            "Receipt #EX-20491. Thank you for your purchase at Example Coffee Co. 2 × Latte $9.00, Tax $0.72, Total charged to card ending 0000: $9.72. Oct 28, 2026",
            app: "Mail"),
        file(
            "zh", "contract_legal", "软件开发外包合同（示例）.docx", kind: "document",
            uti: "org.openxmlformats.wordprocessingml.document", size: 48_120,
            excerpt:
                "甲方：示例科技有限公司 乙方：示例软件工作室 第一条 项目内容 乙方为甲方开发移动应用 第五条 违约责任 任何一方违反本合同约定，应向对方支付违约金 第八条 争议解决 本合同适用中华人民共和国法律"
        ),
        text(
            "en", "contract_legal",
            "MUTUAL NON-DISCLOSURE AGREEMENT. This Agreement is entered into by and between Example Corp and the Recipient. 1. Definition of Confidential Information. 4. Term: the obligations herein shall survive for three (3) years. Governing law: State of California.",
            app: "Preview"),
        file(
            "zh", "id_document", "身份证正反面.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 402_113, pages: 1,
            excerpt: "中华人民共和国 居民身份证 姓名 示例 性别 男 民族 汉 出生 1990年1月1日 住址 示例省示例市示例路1号 签发机关 示例市公安局 有效期限 2020.01.01-2040.01.01"),
        file(
            "en", "id_document", "Passport scan.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 512_000, pages: 1,
            excerpt:
                "PASSPORT Type P Country code UTO Surname SAMPLE Given names ALEX Nationality UTOPIAN Date of birth 01 JAN 1990 Date of expiry 01 JAN 2035 P<UTOSAMPLE<<ALEX<<<<<<<<<<<<"
        ),
        file(
            "zh", "resume", "张示例-简历.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 210_000, pages: 2,
            excerpt:
                "张示例 高级 iOS 工程师 邮箱 sample@example.com 工作经历 2021 至今 示例科技 负责 SwiftUI 客户端架构 教育背景 示例大学 计算机科学 学士 专业技能 Swift、Objective-C、SQLite"
        ),
        file(
            "en", "resume", "Alex Sample CV.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 190_000, pages: 1,
            excerpt:
                "ALEX SAMPLE, Product Designer. Experience: Example Inc. (2020 to present), led the redesign of onboarding. Education: B.A. Design, Example University. Skills: Figma, prototyping, user research."
        ),
        file(
            "zh", "report_doc", "2026 Q3 用户增长分析报告.docx", kind: "document",
            uti: "org.openxmlformats.wordprocessingml.document", size: 96_000,
            excerpt: "摘要 本季度新增用户 12.3 万，环比增长 8%。一、渠道分析 二、留存分析 三、问题与建议 附录：数据口径说明"),
        file(
            "en", "report_doc", "Q3 Infrastructure Proposal.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 320_000,
            pages: 9,
            excerpt:
                "Executive summary. We propose migrating the build fleet to a shared cache. Background. Current state. Cost analysis. Risks. Recommendation and timeline."
        ),
        text(
            "zh", "meeting_notes",
            "周一例会纪要 参会：小王、小李、小张 1. 上周进度：登录页改版完成 2. 本周计划：完成支付流程联调 待办：小李周三前提交测试用例", app: "备忘录"),
        text(
            "en", "meeting_notes",
            "Standup notes 10/28. Attendees: Sam, Kim. Done: API pagination. Blockers: waiting on design. Action items: Kim to update the spec by Friday.",
            app: "Notes"),
        file(
            "zh", "presentation_deck", "新品发布会.key", kind: "presentation", uti: "com.apple.iwork.keynote.key",
            size: 24_000_000, excerpt: "新品发布 市场机会 产品亮点 定价与上市计划 谢谢"),
        file(
            "en", "presentation_deck", "Seed Pitch Deck.pptx", kind: "presentation",
            uti: "org.openxmlformats.presentationml.presentation", size: 8_400_000,
            excerpt: "Example: the problem. Market size $4B. Traction. Team. The ask: $2M seed."),
        file(
            "zh", "paper_book", "基于 Transformer 的中文分词研究.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 1_200_000,
            pages: 14, excerpt: "摘要：本文提出一种基于 Transformer 的中文分词方法。关键词：中文分词；Transformer；序列标注 1 引言 2 相关工作 参考文献"),
        file(
            "en", "paper_book", "attention-retrieval.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 900_000,
            pages: 18,
            excerpt:
                "Abstract. We study attention-based retrieval for long documents. 1 Introduction. 2 Related Work. 3 Method. References: [1] Vaswani et al."
        ),
        file(
            "zh", "data_table", "10月销售明细.csv", kind: "spreadsheet", uti: "public.comma-separated-values-text",
            size: 64_000,
            excerpt: "日期,门店,商品,数量,金额\n2026-10-01,示例一店,咖啡豆,12,1080\n2026-10-01,示例二店,挂耳咖啡,30,450\n2026-10-02,示例一店,滤纸,8,96"
        ),
        file(
            "en", "data_table", "users_export.csv", kind: "spreadsheet", uti: "public.comma-separated-values-text",
            size: 22_000,
            excerpt:
                "id,email,signup_date,plan\n1,a@example.com,2026-01-02,pro\n2,b@example.com,2026-01-05,free\n3,c@example.com,2026-01-09,pro"
        ),
        text(
            "zh", "source_code",
            "// 计算两个日期之间相差的天数\nfunc days(from start: Date, to end: Date) -> Int {\n    Calendar.current.dateComponents([.day], from: start, to: end).day ?? 0\n}",
            app: "Xcode"),
        text(
            "en", "source_code",
            "def fibonacci(n):\n    a, b = 0, 1\n    for _ in range(n):\n        a, b = b, a + b\n    return a\n\nprint(fibonacci(10))",
            app: "Visual Studio Code"),
        text(
            "zh", "log_error",
            "错误：无法连接到数据库\nError: connect ECONNREFUSED 127.0.0.1:5432\n    at TCPConnectWrap.afterConnect [as oncomplete] (node:net:1555:16)\nnpm ERR! code 1",
            app: "终端"),
        text(
            "en", "log_error",
            "Fatal error: Index out of range\nThread 1: EXC_BREAKPOINT (code=1, subcode=0x1a2b3c)\n0  libswiftCore.dylib  _assertionFailure + 156\n1  Example  ListView.body.getter + 88",
            app: "Xcode"),
        text(
            "zh", "config_command",
            "# 安装依赖并启动开发服务器\nbrew install postgresql@16 && export DATABASE_URL=postgres://localhost/dev && npm run dev",
            app: "终端"),
        file(
            "en", "config_command", ".env.example", kind: "code", uti: nil, size: 120,
            excerpt: "NODE_ENV=development\nPORT=3000\nREDIS_URL=redis://localhost:6379\nLOG_LEVEL=debug"),
        file("zh", "design_asset", "App 图标设计稿.fig", kind: "file", uti: nil, size: 3_200_000),
        file(
            "en", "design_asset", "brand-kit-v3.sketch", kind: "file", uti: "com.bohemiancoding.sketch.drawing",
            size: 18_000_000),
        link(
            "zh", "article_link", title: "SwiftUI 新特性详解 - 示例技术博客", url: "https://blog.example.com/swiftui-new",
            excerpt: "本文介绍 macOS 26 中 SwiftUI 的新特性，包括新的布局方式和动画接口。"),
        link(
            "en", "article_link", title: "Understanding Swift Concurrency | Example Docs",
            url: "https://docs.example.com/swift/concurrency"),
        file("zh", "media", "周末 vlog 成片.mp4", kind: "video", uti: "public.mpeg-4", size: 1_240_000_000),
        link(
            "en", "media", title: "Lo-fi beats to code to | Example Music",
            url: "https://music.example.com/playlist/lofi-coding"),
        text(
            "zh", "shopping",
            "订单编号 0000000000 商品：机械键盘 87 键 茶轴 实付款 ¥399.00 物流：示例快递 运单号 EX0000000000 预计 11 月 3 日送达", app: "淘宝"),
        link(
            "en", "shopping", title: "Noise Cancelling Headphones X200 - Example Store",
            url: "https://shop.example.com/products/x200",
            excerpt: "Noise Cancelling Headphones X200, $249. Add to cart. Free shipping. 4.6 stars from 1,203 reviews."
        ),
        file(
            "zh", "travel", "电子客票行程单.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 88_000, pages: 1,
            excerpt: "航空运输电子客票行程单 旅客姓名 示例 航班 EX0000 上海虹桥—北京首都 2026-11-12 08:00 起飞 座位 32A 票价 ¥1,080"),
        text(
            "en", "travel",
            "Booking confirmation: Example Hotel Lisbon. Check-in Nov 20, 2026, check-out Nov 23, 2026. 1 room, 2 guests. Confirmation number EXH12345.",
            app: "Mail"),
        text("zh", "contact_address", "收件人：王示例 电话：138 0000 0000 地址：示例省示例市示例区示例路 88 号 3 栋 1201", app: "微信"),
        text(
            "en", "contact_address",
            "Jordan Sample\nSenior Engineer, Example Corp\njordan@example.com\n+1 (555) 010-0000\n1 Example Way, Springfield",
            app: "Mail"),
        file("zh", "software", "示例输入法_6.2.dmg", kind: "installer", uti: "com.apple.disk-image-udif", size: 85_000_000),
        link(
            "en", "software", title: "Download Example Editor for macOS", url: "https://example.com/download/mac",
            excerpt: "Example Editor 3.4 for Mac. Universal. Requires macOS 14 or later. Download .dmg"),
        text("zh", "other", "今晚吃火锅还是烤肉？大家投个票吧", app: "微信"),
        text(
            "en", "other", "The quick brown fox jumps over the lazy dog. Placeholder text for layout testing.",
            app: "TextEdit"),
        // 只有文件名和元数据，没有正文（PRD-03 §9：加密、损坏或无法解析的文档）
        file("zh", "contract_legal", "劳动合同_示例.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 350_000),
        file("zh", "invoice_receipt", "增值税专用发票_202610.pdf", kind: "pdf", uti: "com.adobe.pdf", size: 120_000),
        file(
            "zh", "presentation_deck", "季度汇报.pptx", kind: "presentation",
            uti: "org.openxmlformats.presentationml.presentation", size: 6_000_000),
    ]
}
