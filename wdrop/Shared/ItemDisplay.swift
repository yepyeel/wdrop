import Core
import Foundation

// 条目的显示名称和图标。放在 Shared：管理窗口和 Sheet 的操作（ItemActions）都要用，
// 回归脚本只编译 Shared 和 Sheet，不编译管理窗口。

extension Item {
    /// 列表中显示的名称。CB-15：敏感内容不显示文字；剪贴板图片没有标题，显示类型的名称。
    var displayTitle: String {
        if isSensitive { return String(localized: "Sensitive content") }
        return title.isEmpty ? String(localized: kind.singularTitle) : title
    }
}

extension ItemKind {
    /// 列表中类型的名称（单数）。
    var singularTitle: LocalizedStringResource {
        switch self {
        case .image: LocalizedStringResource("kind.single.image", defaultValue: "Image")
        case .video: LocalizedStringResource("kind.single.video", defaultValue: "Video")
        case .audio: LocalizedStringResource("kind.single.audio", defaultValue: "Audio")
        case .pdf: LocalizedStringResource("kind.single.pdf", defaultValue: "PDF")
        case .document: LocalizedStringResource("kind.single.document", defaultValue: "Document")
        case .spreadsheet: LocalizedStringResource("kind.single.spreadsheet", defaultValue: "Spreadsheet")
        case .presentation: LocalizedStringResource("kind.single.presentation", defaultValue: "Presentation")
        case .code: LocalizedStringResource("kind.single.code", defaultValue: "Code")
        case .archive: LocalizedStringResource("kind.single.archive", defaultValue: "Archive")
        case .installer: LocalizedStringResource("kind.single.installer", defaultValue: "Installer")
        case .app: LocalizedStringResource("kind.single.app", defaultValue: "App")
        case .folder: LocalizedStringResource("kind.single.folder", defaultValue: "Folder")
        case .text: LocalizedStringResource("kind.single.text", defaultValue: "Text")
        case .richText: LocalizedStringResource("kind.single.richText", defaultValue: "Rich Text")
        case .link: LocalizedStringResource("kind.single.link", defaultValue: "Link")
        case .color: LocalizedStringResource("kind.single.color", defaultValue: "Color")
        case .file: LocalizedStringResource("kind.single.file", defaultValue: "File")
        }
    }

    /// 类型的图标。
    var systemImage: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .pdf: "doc.richtext"
        case .document: "doc.text"
        case .spreadsheet: "tablecells"
        case .presentation: "rectangle.on.rectangle"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .archive: "archivebox"
        case .installer: "shippingbox"
        case .app: "app"
        case .folder: "folder"
        case .text: "text.alignleft"
        case .richText: "textformat"
        case .link: "link"
        case .color: "paintpalette"
        case .file: "doc"
        }
    }
}
