import Classification
import Foundation

/// 分类的显示名（PRD-03 §6）：内置类目按界面语言本地化，用户起的名字原样显示（D-84）。
/// 搜索时中英文名称都能匹配（SE-02）。
enum CategoryName {
    static func title(for key: String) -> LocalizedStringResource {
        if let name = CategoryCatalog.stored().displayName(for: key) {
            return LocalizedStringResource(String.LocalizationValue(name))
        }
        return builtInTitle(for: key)
    }

    private static func builtInTitle(for key: String) -> LocalizedStringResource {
        switch key {
        case "invoice_receipt": LocalizedStringResource("category.invoice_receipt", defaultValue: "Invoices & Receipts")
        case "contract_legal": LocalizedStringResource("category.contract_legal", defaultValue: "Contracts & Legal")
        case "id_document": LocalizedStringResource("category.id_document", defaultValue: "IDs & Certificates")
        case "resume": LocalizedStringResource("category.resume", defaultValue: "Résumés")
        case "report_doc": LocalizedStringResource("category.report_doc", defaultValue: "Reports & Docs")
        case "meeting_notes": LocalizedStringResource("category.meeting_notes", defaultValue: "Meeting Notes")
        case "presentation_deck": LocalizedStringResource("category.presentation_deck", defaultValue: "Slides")
        case "paper_book": LocalizedStringResource("category.paper_book", defaultValue: "Papers & Books")
        case "data_table": LocalizedStringResource("category.data_table", defaultValue: "Data")
        case "source_code": LocalizedStringResource("category.source_code", defaultValue: "Code")
        case "log_error": LocalizedStringResource("category.log_error", defaultValue: "Logs & Errors")
        case "config_command": LocalizedStringResource("category.config_command", defaultValue: "Config & Commands")
        case "screenshot_chat": LocalizedStringResource("category.screenshot_chat", defaultValue: "Chat Screenshots")
        case "screenshot_ui": LocalizedStringResource("category.screenshot_ui", defaultValue: "UI Screenshots")
        case "design_asset": LocalizedStringResource("category.design_asset", defaultValue: "Design Assets")
        case "photo": LocalizedStringResource("category.photo", defaultValue: "Photos")
        case "article_link": LocalizedStringResource("category.article_link", defaultValue: "Articles")
        case "media": LocalizedStringResource("category.media", defaultValue: "Media")
        case "shopping": LocalizedStringResource("category.shopping", defaultValue: "Shopping")
        case "travel": LocalizedStringResource("category.travel", defaultValue: "Travel")
        case "contact_address": LocalizedStringResource("category.contact_address", defaultValue: "Contacts")
        case "software": LocalizedStringResource("category.software", defaultValue: "Software")
        case "other": LocalizedStringResource("category.other", defaultValue: "Other")
        default: LocalizedStringResource(String.LocalizationValue(key))
        }
    }

    /// SE-02：名称（当前语言、简体中文、英文）中含有 `term` 的分类键。
    static func keys(matching term: String) -> [String] {
        let catalog = CategoryCatalog.stored()
        let builtIn = searchNames.filter { $0.value.contains { $0.localizedCaseInsensitiveContains(term) } }.map(\.key)
        let custom = catalog.custom.filter { $0.name.localizedCaseInsensitiveContains(term) }.map(\.key)
        let renamed = catalog.renamed.filter { $0.value.localizedCaseInsensitiveContains(term) }.map(\.key)
        return Array(Set(builtIn + custom + renamed))
    }

    static func searchableNames() -> [String: [String]] {
        let catalog = CategoryCatalog.stored()
        var names = searchNames
        for category in catalog.custom { names[category.key, default: []].append(category.name) }
        for (key, name) in catalog.renamed { names[key, default: []].append(name) }
        return names
    }

    private static let searchNames: [String: [String]] = Dictionary(
        uniqueKeysWithValues: Categories.defaults.map { category in
            let resource = builtInTitle(for: category.key)
            let names: Set<String> = [
                String(localized: resource),
                // 英文是开发语言，编译后没有单独的表，直接用默认值
                String(localized: resource.defaultValue),
                chinese?.localizedString(forKey: resource.key, value: nil, table: nil) ?? resource.key,
            ]
            return (category.key, names.filter { $0 != resource.key })
        })

    private static let chinese = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:))
}
