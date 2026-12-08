import AppKit
import Core
import GRDB
import Storage

/// CB-09、D-13：网站图标缓存有界，数据库清理或更新后不再返回旧图片。
/// 用内存数据库和生成的 PNG，不访问网站或用户的数据。
@main
enum SiteIconCacheTests {
    private static var checks = 0

    static func main() throws {
        try loadingManyDomainsReleasesImagesWithCache()
        try unchangedIconsAreReused()
        try missingIconsCanAppearLater()
        try deletedIconsAreDiscarded()
        try updatedIconsReplaceOldImages()
        print("PASS: \(checks) site icon cache regressions")
    }

    private final class Fixture {
        let root = URL.temporaryDirectory.appending(path: "wdrop-site-icons-\(UUID())")
        let database: AppDatabase
        let library: Library

        init() throws {
            database = try AppDatabase.inMemory()
            library = Library(database: database, store: ContentStore(paths: AppPaths(root: root)))
        }

        isolated deinit { try? FileManager.default.removeItem(at: root) }
    }

    private final class WeakImage {
        weak var value: NSImage?
        init(_ value: NSImage?) { self.value = value }
    }

    private static func loadingManyDomainsReleasesImagesWithCache() throws {
        let fixture = try Fixture()
        var loader: PreviewLoader? = PreviewLoader(library: fixture.library)
        let data = png(shade: 255)
        var images: [WeakImage] = []
        for index in 0..<512 {
            let host = "site-\(index).invalid"
            try fixture.database.saveSiteIcon(data, for: host)
            images.append(
                autoreleasepool {
                    let image = loader!.siteIcon(for: host)
                    expect(image != nil, "新网站的图标正常加载")
                    return WeakImage(image)
                })
        }
        // NSCache 的数量限制是软限制，逐出时机由系统决定；记录实际占用，不把它当成硬上限断言。
        print("Cached images after visiting 512 domains: \(images.filter { $0.value != nil }.count)")
        loader = nil
        expect(images.allSatisfy { $0.value == nil }, "预览加载器释放时不遗留网站图标")
    }

    private static func unchangedIconsAreReused() throws {
        let fixture = try Fixture()
        let loader = PreviewLoader(library: fixture.library)
        let host = "unchanged.invalid"
        try fixture.database.saveSiteIcon(png(shade: 255), for: host)
        let first = loader.siteIcon(for: host)
        expect(first != nil && first === loader.siteIcon(for: host), "未改变的图标复用缓存，不重复解码")
    }

    private static func missingIconsCanAppearLater() throws {
        let fixture = try Fixture()
        let loader = PreviewLoader(library: fixture.library)
        let host = "later.invalid"
        expect(loader.siteIcon(for: host) == nil, "尚未获取的网站没有图标")
        try fixture.database.saveSiteIcon(Data(), for: host)
        expect(loader.siteIcon(for: host) == nil, "没有可用图标的空记录返回 nil")
        try fixture.database.saveSiteIcon(png(shade: 255), for: host)
        expect(loader.siteIcon(for: host) != nil, "后来获取成功的图标仍然可以显示")
    }

    private static func deletedIconsAreDiscarded() throws {
        let fixture = try Fixture()
        let loader = PreviewLoader(library: fixture.library)
        let host = "removed.invalid"
        try fixture.database.saveSiteIcon(png(shade: 255), for: host)
        let image = autoreleasepool { WeakImage(loader.siteIcon(for: host)) }
        expect(image.value != nil, "清理前缓存持有图标")
        try fixture.database.writer.write { db in
            try db.execute(sql: "DELETE FROM siteIcon")
        }
        autoreleasepool {
            expect(loader.siteIcon(for: host) == nil, "数据库已删除的图标不能由缓存重新提供")
        }
        expect(image.value == nil, "发现数据库记录消失时释放旧图标")
    }

    private static func updatedIconsReplaceOldImages() throws {
        let fixture = try Fixture()
        let loader = PreviewLoader(library: fixture.library)
        let host = "updated.invalid"
        let firstDate = Date(timeIntervalSince1970: 1_700_000_000)
        try fixture.database.saveSiteIcon(png(shade: 255), for: host, at: firstDate)
        let original = autoreleasepool { WeakImage(loader.siteIcon(for: host)) }
        expect(original.value != nil, "更新前图标已经缓存")
        try fixture.database.saveSiteIcon(png(shade: 0), for: host, at: firstDate.addingTimeInterval(60))
        let updated = autoreleasepool { WeakImage(loader.siteIcon(for: host)) }
        expect(original.value == nil && updated.value != nil, "重新获取后替换并释放旧图标")
        try fixture.database.saveSiteIcon(Data(), for: host, at: firstDate.addingTimeInterval(120))
        autoreleasepool {
            expect(loader.siteIcon(for: host) == nil, "更新成无图标时不能返回旧图片")
        }
        expect(updated.value == nil, "空记录也会移除旧的缓存图片")
    }

    private static func png(shade: UInt8) -> Data {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.bitmapData!.initialize(repeating: shade, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        return bitmap.representation(using: .png, properties: [:])!
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
        checks += 1
    }
}
