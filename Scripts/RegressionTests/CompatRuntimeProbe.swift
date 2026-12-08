import AppKit
import Core
import CoreText
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

@testable import Extraction

/// Issue #3：在目标系统上实际运行 wdropkit 中按系统分支或换了类型的部分（T1、T3），不打开窗口、不读写用户数据。
/// - 数据库观察（`AsyncValueObservation`）在插入条目后给出新结果；
/// - 图片文字识别走当前系统选择的接口（macOS 26 之前是 `VNRecognizeTextRequest`），能读出中英文。
@main
struct CompatRuntimeProbe {
    nonisolated(unsafe) static var checks = 0

    static func main() async {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        print("macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        do {
            try await verifyObservation()
            await verifyTextRecognition()
        } catch {
            fail("运行出错：\(error)")
        }
        print("PASS: \(checks) compat runtime checks")
    }

    /// T1：列表和计数照常实时刷新。
    private static func verifyObservation() async throws {
        let database = try AppDatabase.inMemory()
        let observed = Task { () throws -> (initial: [Item]?, updated: [Item]?) in
            var iterator = database.observeItems(in: .clipboard, limit: 10).makeAsyncIterator()
            let initial = try await iterator.next()
            _ = try database.insert(Item(zone: .clipboard, kind: .text, title: "探针", searchText: "探针"))
            return (initial, try await iterator.next())
        }
        // 5 秒内没有新结果就取消，观察会以取消错误结束
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            observed.cancel()
        }
        let result = try await observed.value
        timeout.cancel()
        expect(result.initial?.isEmpty == true, "空数据库的初始结果应为空")
        expect(result.updated?.map(\.title) == ["探针"], "插入后观察应给出新条目，实际 \(String(describing: result.updated))")

        var counts = database.observeSidebarCounts().makeAsyncIterator()
        let sidebar = try await counts.next()
        expect(sidebar?.clipboard == 1, "侧边栏计数应为 1，实际 \(String(describing: sidebar))")
        print("observation: ok")
    }

    /// T3：图片里的文字可以搜到。
    private static func verifyTextRecognition() async {
        let engine = TextRecognizer.Engine.preferred
        print("text recognition engine: \(engine)")
        if #available(macOS 26, *) {
            expect(engine == .current, "macOS 26 起应使用新接口")
        } else {
            expect(engine == .legacy, "macOS 26 之前应使用 VNRecognizeTextRequest")
        }
        guard let image = png(["发票号码 20261102", "Invoice total $42.00", "会议纪要：周一例会"]) else {
            fail("无法生成测试图片")
        }
        let start = ContinuousClock.now
        let text = await TextRecognizer.recognize(.data(image))
        print(
            "recognized in \(ContinuousClock.now - start): \(text?.replacingOccurrences(of: "\n", with: " | ") ?? "nil")"
        )
        expect(text?.contains("发票号码") == true, "应识别出中文")
        expect(text?.contains("Invoice") == true, "应识别出英文")
        expect(await TextRecognizer.recognize(.data(Data("不是图片".utf8))) == nil, "读不了的数据没有结果")
    }

    // MARK: - 工具

    /// 白底黑字的 PNG，每行一段文字（和 ExtractionTests 的测试图相同）。
    private static func png(_ lines: [String]) -> Data? {
        let width = 1_000
        let lineHeight = 110
        let height = lineHeight * lines.count + 40
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 56, nil)
        for (index, line) in lines.enumerated() {
            let text = NSAttributedString(
                string: line,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
                ])
            context.textPosition = CGPoint(x: 30, y: height - lineHeight * (index + 1))
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func expect(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }
}
