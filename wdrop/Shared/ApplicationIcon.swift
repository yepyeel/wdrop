import AppKit

/// D-54：应用自身的图标统一读取当前包，避免运行中的系统界面继续使用旧构建的缓存。
enum ApplicationIcon {
    static let image: NSImage = {
        let name =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String
        let url = name.flatMap { name in
            Bundle.main.url(forResource: (name as NSString).deletingPathExtension, withExtension: "icns")
        }
        return url.flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage
    }()

    static func install() {
        NSApp.applicationIconImage = image
    }
}
