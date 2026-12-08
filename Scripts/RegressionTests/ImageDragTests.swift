import AppKit
import Capture
import Core
import Storage
import SwiftUI

/// ST-25、D-42：调用真实拖出代码，检查导出文件名、文件 URL 和原始图片数据。
@main
enum ImageDragTests {
    private static var checks = 0

    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let root = URL.temporaryDirectory.appending(path: "wdrop-image-drag-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase.inMemory()
        let library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let recorder = ClipboardRecorder(
            database: database, pasteboard: pasteboard, ownBundleID: "test.image-drag")
        let controller = SheetController(
            library: library, recorder: recorder, collections: CollectionList(database: database),
            toast: ToastController(), confirmation: ConfirmationController(),
            environment: .init(pasteboard: pasteboard), onOpenSettings: {}, onOpenManager: {})

        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.setColor(.red, atX: 0, y: 0)
        let formats: [(type: String, data: Data, fileExtension: String)] = [
            ("public.png", bitmap.representation(using: .png, properties: [:])!, "png"),
            ("public.tiff", bitmap.tiffRepresentation!, "tiff"),
        ]
        for format in formats {
            for zone in [Zone.clipboard, .library] {
                for name in [String?.none, "旅行照片", "旅行照片.\(format.fileExtension.uppercased())", "版本.2"] {
                    var item = try database.insert(
                        Item(zone: zone, kind: .image, title: "Image (1 × 1)"),
                        representations: [.init(itemIndex: 0, type: format.type, data: format.data)])
                    if let name {
                        try database.rename(item.id, to: name)
                        item = try database.item(id: item.id)!
                    }
                    let prepared = try controller.pasteboardWriters(for: item)
                    let url = prepared.export.urls.first!
                    let writer = prepared.writers.first as! NSPasteboardItem
                    let title = name ?? String(localized: "Image")
                    let expected =
                        name?.hasSuffix(format.fileExtension.uppercased()) == true
                        ? title : title + "." + format.fileExtension
                    expect(url.lastPathComponent == expected, "图片拖出必须使用显示名并保留正确扩展名")
                    expect(writer.string(forType: .fileURL) == url.absoluteString, "交给目标 App 的 URL 必须一致")
                    expect(try Data(contentsOf: url) == format.data, "导出的图片不能被重新编码或损坏")
                    expect(writer.data(forType: .init(format.type)) == format.data, "拖拽仍保留原始图片格式")
                    try FileManager.default.removeItem(at: url.deletingLastPathComponent())
                }
            }
        }
        print("PASS: \(checks) image drag regressions")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL: \(message)")
            exit(1)
        }
        checks += 1
    }
}
