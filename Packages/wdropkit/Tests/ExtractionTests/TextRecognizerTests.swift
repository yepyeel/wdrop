import Foundation
import Testing

@testable import Extraction

/// 图片文字识别（SE-07）：用 Vision 在本机识别中英文。第一次运行要加载识别模型，会慢一些。
struct TextRecognizerTests {
    /// SE-07：原图和放大图可能各自把「餐」认错，不能只保留其中一次识别。
    @Test func supplementsSearchTextWithoutReplacingOriginalMatches() {
        let text = TextRecognizer.searchableText(
            primary: ["套䬸限额", "升级套餐", "每周限额"],
            supplemental: ["套餐限额", "升级套督", "每周限额"], limit: 4_000)

        #expect(text == "套䬸限额\n升级套餐\n每周限额\n套餐限额\n升级套督")
        #expect(TextRecognizer.searchableText(primary: [], supplemental: ["套餐限额"], limit: 2) == "套餐")
        #expect(TextRecognizer.searchableText(primary: [], supplemental: [], limit: 4_000) == nil)
    }

    /// 放大缓冲区有像素和边长上限；不可读的图片不分配缓冲区。
    @Test func supplementalImageHasABoundedSize() throws {
        let small = try TestImages.png(["套餐限额"])
        let enlarged = try #require(TextRecognizer.supplementalImage(of: .data(small)))
        #expect(enlarged.width == 2_000)
        #expect(enlarged.height == 300)
        #expect(enlarged.width * enlarged.height <= TextRecognizer.maximumSupplementalPixels)
        let large = try TestImages.png(Array(repeating: "套餐限额", count: 10))
        #expect(TextRecognizer.supplementalImage(of: .data(large)) == nil)
        #expect(TextRecognizer.supplementalImage(of: .data(Data("不是图片".utf8))) == nil)
    }

    /// macOS 26 起用新接口，更早的系统用 `VNRecognizeTextRequest`；两种都在开发机上跑同一批图片。
    @Test(.timeLimit(.minutes(2)), arguments: TextRecognizer.Engine.allCases)
    func recognizesChineseAndEnglishInReadingOrder(engine: TextRecognizer.Engine) async throws {
        let image = try TestImages.png(["发票号码 20261102", "Invoice total $42.00", "会议纪要：周一例会"])

        let text = try #require(await TextRecognizer.recognize(.data(image), limit: 4_000, engine: engine))

        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.count >= 3)
        #expect(lines.first?.contains("发票号码") == true)
        #expect(lines.dropFirst().first?.contains("Invoice") == true)
        // 原图的三行保持阅读顺序，放大识别中不同的行追加在后面。
        #expect(lines.dropFirst(2).first?.contains("会议纪要") == true)
    }

    /// 内容库中的文件没有扩展名，按内容判断格式。
    @Test(.timeLimit(.minutes(2)), arguments: TextRecognizer.Engine.allCases)
    func readsFilesWithoutAnExtension(engine: TextRecognizer.Engine) async throws {
        let url = URL.temporaryDirectory.appending(path: "wdrop-recognizer-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        try TestImages.png(["登机牌 座位 32A"]).write(to: url)

        let text = await TextRecognizer.recognize(.file(url), limit: 4_000, engine: engine)

        #expect(text?.contains("登机牌") == true)
    }

    /// 读不了的数据和没有文字的图片都没有结果。
    @Test(.timeLimit(.minutes(2)), arguments: TextRecognizer.Engine.allCases)
    func unreadableOrBlankImagesHaveNoText(engine: TextRecognizer.Engine) async throws {
        #expect(await TextRecognizer.recognize(.data(Data("不是图片".utf8)), limit: 4_000, engine: engine) == nil)
        #expect(await TextRecognizer.recognize(.data(try TestImages.png([""])), limit: 4_000, engine: engine) == nil)
        #expect(
            await TextRecognizer.recognize(
                .file(URL(filePath: "/nonexistent/image.png")), limit: 4_000, engine: engine) == nil)
        // 截断的 PNG：能读出尺寸，但解码失败。
        let truncated = try TestImages.png(["损坏的图片"]).prefix(200)
        #expect(await TextRecognizer.recognize(.data(Data(truncated)), limit: 4_000, engine: engine) == nil)
    }

    /// 超过像素上限的图片不识别，也不分配解码缓冲区。
    @Test(arguments: TextRecognizer.Engine.allCases)
    func oversizedImagesAreSkipped(engine: TextRecognizer.Engine) async throws {
        let oversized = try TestImages.blankPNG(width: 12_000, height: 9_000)
        #expect(await TextRecognizer.recognize(.data(oversized), limit: 4_000, engine: engine) == nil)
    }

    /// 生产代码在 macOS 26 起用新接口，更早的系统用旧接口。
    @Test func preferredEngineFollowsTheSystemVersion() {
        if #available(macOS 26, *) {
            #expect(TextRecognizer.Engine.preferred == .current)
        } else {
            #expect(TextRecognizer.Engine.preferred == .legacy)
        }
    }

    /// 任务取消后旧接口不再返回结果。
    @Test func legacyRecognitionStopsWhenCancelled() async throws {
        let image = try TestImages.png(["取消识别"])
        let task = Task { try await TextRecognizer.legacyLines(in: .data(image)) }
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
    }

    /// 和正文摘录一样最多保留 `limit` 个字。
    @Test(.timeLimit(.minutes(2)), arguments: TextRecognizer.Engine.allCases)
    func textIsLimited(engine: TextRecognizer.Engine) async throws {
        let text = await TextRecognizer.recognize(
            .data(try TestImages.png(["Quarterly budget review"])), limit: 9, engine: engine)

        #expect(text?.count ?? 0 <= 9)
        #expect(text?.hasPrefix("Quarterly") == true)
    }
}
