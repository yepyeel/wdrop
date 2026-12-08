/// 分类的类目（PRD-03 §6）。键和描述发送给分类服务，使用英文（AGENTS.md）；显示名由 App 按界面语言本地化。
public struct CategoryDefinition: Sendable, Hashable {
    public let key: String
    /// 发送给分类服务的描述。
    public let description: String

    public init(key: String, description: String) {
        self.key = key
        self.description = description
    }
}

public enum Categories {
    /// 不属于其他类目时的选项，不可删除（PRD-03 §6）。
    public static let other = "other"

    /// 只适用于图片的类目。图片暂不分类（D-33），这些类目只在手动分类时可选。
    public static let imageOnly: Set<String> = ["screenshot_chat", "screenshot_ui", "photo"]

    /// 默认类目（PRD-03 §6，Q-03 当前建议）。
    public static let defaults: [CategoryDefinition] = [
        .init(key: "invoice_receipt", description: "Invoice, receipt, bill or payment record"),
        .init(key: "contract_legal", description: "Contract, agreement, terms or other legal document"),
        .init(
            key: "id_document",
            description: "ID card, passport, license, certificate or other identity document"),
        .init(key: "resume", description: "Résumé, CV or personal profile"),
        .init(
            key: "report_doc",
            description: "Report, proposal, specification, analysis or other work document"),
        .init(key: "meeting_notes", description: "Meeting notes, minutes or to-do list"),
        .init(key: "presentation_deck", description: "Presentation slides or pitch deck"),
        .init(key: "paper_book", description: "Academic paper, e-book, manual or long reading material"),
        .init(key: "data_table", description: "Spreadsheet, CSV, dataset or structured data export"),
        .init(key: "source_code", description: "Source code, script or code snippet"),
        .init(
            key: "log_error",
            description:
                "Log output, stack trace, terminal output or error message, including screenshots of errors"),
        .init(key: "config_command", description: "Configuration file, environment settings or shell command"),
        .init(key: "screenshot_chat", description: "Screenshot of a chat or messaging conversation"),
        .init(key: "screenshot_ui", description: "Screenshot of an app, website or user interface"),
        .init(key: "design_asset", description: "Icon, logo, illustration, mockup or design source file"),
        .init(key: "photo", description: "Photograph of people, places or objects"),
        .init(key: "article_link", description: "Article, blog post, news or documentation page"),
        .init(key: "media", description: "Video, music, podcast or link to media content"),
        .init(key: "shopping", description: "Product page, order, shipping or shopping information"),
        .init(key: "travel", description: "Ticket, booking, itinerary or map location"),
        .init(
            key: "contact_address",
            description: "Phone number, email address, postal address or contact card"),
        .init(key: "software", description: "App, installer or software download"),
        .init(key: other, description: "Anything that does not fit the other categories"),
    ]

    /// 发送给分类服务的选项（D-81）：发送的只有文字和文件信息，图片类目对它们不可能是对的。
    public static let automatic = defaults.filter { !imageOnly.contains($0.key) }
}
