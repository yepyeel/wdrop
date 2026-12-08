import AppKit
import Capture
import Core
import Search
import Storage
import SwiftUI

/// SE-06、D-51：使用真正的卡片和富文本读取流程，核对匹配是否出现在渲染结果中。
@main
enum SearchHighlightTests {
    private static var checks = 0

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let root = URL.temporaryDirectory.appending(path: "wdrop-search-highlight-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase.inMemory()
        let previews = PreviewLoader(
            library: Library(database: database, store: ContentStore(paths: AppPaths(root: root))))

        let samples: [(name: String, text: String, query: String)] = [
            ("visible", "first line\nneedle is here", "needle"),
            ("uppercase words", String(repeating: "WARNING ", count: 19) + "needle", "needle"),
            ("wide letters", String(repeating: "W", count: 140) + " needle", "needle"),
            ("Chinese", String(repeating: "这是较长的内容，", count: 50) + "预算", "预算"),
            ("emoji", String(repeating: "👨‍👩‍👧‍👦 ", count: 80) + "needle", "needle"),
            ("later line", String(repeating: "earlier line\n", count: 20) + "prefix needle here", "needle"),
            ("CRLF", String(repeating: "earlier line\r\n", count: 20) + "needle here", "needle"),
            ("long paragraph", String(repeating: "lorem ipsum dolor ", count: 300) + "the needle here", "needle"),
            ("long word", String(repeating: "W", count: 5_000) + "needle", "needle"),
        ]
        for size in CardSize.allCases {
            for sample in samples {
                let highlight = SearchHighlight(sample.query)!
                let content = TextPreviewContent.make(
                    text: sample.text, richText: nil, highlight: highlight, cardSize: size)
                expect(String(content.characters).contains(sample.query), "\(sample.name): 截取后仍包含匹配")
                if sample.name == "visible" {
                    expect(String(content.characters) == sample.text, "第一处匹配可见时保留开头")
                }
                if sample.name == "later line" {
                    expect(String(content.characters) == "…prefix needle here", "从匹配所在行开始")
                }
                if sample.name == "long paragraph" {
                    let firstWord = String(content.characters).dropFirst().split(separator: " ").first!
                    expect(["lorem", "ipsum", "dolor", "the"].contains(String(firstWord)), "不截断英文单词")
                }
                let item = Item(zone: .clipboard, kind: .text, title: "Probe", searchText: sample.text)
                for scheme in [ColorScheme.light, .dark] {
                    let card = ItemCard(item: item, isSelected: false, number: nil, previews: previews)
                        .environment(\.searchHighlight, highlight)
                        .environment(\.cardSize, size)
                        .environment(\.colorScheme, scheme)
                    expect(hasVisibleHighlight(card), "\(sample.name), \(size), \(scheme): 真正的卡片必须显示高亮")
                }
            }
        }

        // 真实捕获流程会从搜索字段去掉开头空行，RTF 则原样保留。
        for source in [
            String(repeating: "\n", count: 10) + "needle is here",
            String(repeating: "earlier paragraph\n", count: 200) + "needle is after the loaded RTF",
            "needle is bold",
        ] {
            let attributed = NSAttributedString(string: source, attributes: [.font: NSFont.boldSystemFont(ofSize: 24)])
            let rtf = try attributed.data(
                from: NSRange(location: 0, length: attributed.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            let entry = ClipboardEntry(
                ClipboardSnapshot(formats: [.init(itemIndex: 0, type: "public.rtf", data: rtf)]))!
            let item = try database.insert(entry.item, representations: entry.representations)
            let richText = await previews.richText(for: item)!
            let highlight = SearchHighlight("needle")!
            for size in CardSize.allCases {
                let content = TextPreviewContent.make(
                    text: item.searchText, richText: richText, highlight: highlight, cardSize: size)
                expect(String(content.characters).contains("needle"), "富文本仍包含匹配")
                if source.hasPrefix("\n") {
                    expect(item.searchText == "needle is here", "捕获时确实去掉了搜索文本的空行")
                    expect(String(content.characters).hasPrefix("…needle"), "RTF 开头的空行不能挡住匹配")
                }
                if source == "needle is bold" {
                    expect(String(content.characters) == source, "可见的富文本保持原文")
                    let originalFont =
                        NSAttributedString(richText).attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                    let actualFont = NSAttributedString(content).attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                    expect(actualFont == originalFont && actualFont != nil, "可见的富文本保留粗体")
                }
                for scheme in [ColorScheme.light, .dark] {
                    let view = TextPreview(text: content)
                        .frame(width: size.size.width, height: size.size.height - 71)
                        .clipped()
                        .environment(\.cardSize, size)
                        .environment(\.colorScheme, scheme)
                    expect(hasVisibleHighlight(view), "\(size), \(scheme): 富文本预览必须显示高亮")
                }
                let cleared = TextPreviewContent.make(
                    text: item.searchText, richText: richText, highlight: nil, cardSize: size)
                expect(cleared == richText, "清空搜索后恢复原来的富文本")
            }
        }

        let longText = String(repeating: "earlier\n", count: 20) + "needle " + String(repeating: "字", count: 2_000)
        let excerpt = TextPreviewContent.make(
            text: longText, richText: nil, highlight: SearchHighlight("needle"), cardSize: .medium)
        expect(excerpt.characters.count == 1_001, "截取长度有上限，不为全文排版")
        let unmatched = TextPreviewContent.make(
            text: "body", richText: nil, highlight: SearchHighlight("title"), cardSize: .medium)
        expect(unmatched == AttributedString("body"), "只匹配标题时不改正文")
        let prefix = String(repeating: "前\n", count: 496) + "needle  "
        let tailMatch = TextPreviewContent.make(
            text: prefix, richText: nil, highlight: SearchHighlight("needle"), cardSize: .medium
        ) { prefix + "following context" }
        expect(String(tailMatch.characters) == "…needle  following context", "卡片能显示跨过截断点的搜索上下文")
        let afterPrefix = TextPreviewContent.make(
            text: prefix, richText: nil, highlight: SearchHighlight("later"), cardSize: .medium
        ) { prefix + "\nlater match" }
        expect(String(afterPrefix.characters) == "…later match", "高亮能定位文本开头之后的搜索结果")
        print("PASS: \(checks) search highlight regressions")
    }

    private static func hasVisibleHighlight(_ content: some View) -> Bool {
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.cgImage else { fatalError("无法渲染测试卡片") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        var yellowPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                    color.alphaComponent > 0.5, color.redComponent > 0.7,
                    color.greenComponent > 0.6, color.blueComponent < 0.6
                {
                    yellowPixels += 1
                }
            }
        }
        return yellowPixels > 100
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL: \(message)")
            exit(1)
        }
        checks += 1
    }
}
