import AppKit
import Core

/// ST-06：Finder「服务」菜单的两个入口。返回前读完服务剪贴板，耗时导入交给共用的文件流程。
final class FinderServices: NSObject {
    private let importFiles: ([URL], Zone) async -> Void
    private var pendingImports: [(files: [URL], zone: Zone)] = []
    private var isImporting = false

    init(importFiles: @escaping ([URL], Zone) async -> Void) {
        self.importFiles = importFiles
        super.init()
    }

    @objc func addToShelf(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        receive(pasteboard, to: .shelf, error: error)
    }

    @objc func pinToLibrary(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        receive(pasteboard, to: .library, error: error)
    }

    private func receive(
        _ pasteboard: NSPasteboard, to zone: Zone, error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        error?.pointee = nil
        var urls =
            pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        // Finder 的旧式服务剪贴板用路径数组传递文件；不把普通文字或网页 URL 当作文件。
        if urls.isEmpty,
            let paths = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
                as? [String],
            paths.allSatisfy({ $0.hasPrefix("/") })
        {
            urls = paths.map { URL(filePath: $0) }
        }
        guard !urls.isEmpty else {
            error?.pointee = String(localized: "Choose one or more files or folders in Finder.") as NSString
            return
        }
        // ST-06、ST-21：连续服务请求依次处理；不能让后来的大文件确认自动取消前一个请求。
        // 排队前已经读完服务剪贴板，后续请求替换剪贴板不会改变这里的文件清单。
        pendingImports.append((urls, zone))
        guard !isImporting else { return }
        isImporting = true
        Task {
            defer { isImporting = false }
            while !pendingImports.isEmpty {
                let request = pendingImports.removeFirst()
                await importFiles(request.files, request.zone)
            }
        }
    }
}
