import Core
import Foundation
import Storage
import Testing

@testable import Capture

/// CB-05、CB-08、ST-13：实际捕获、成员操作和再次复制必须保留完整的文件组。
final class ClipboardStackTests {
    private let root = URL.temporaryDirectory.appending(path: "wdrop-clipboard-stack-\(UUID())")
    private let library: Library
    private let urls: [URL]

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root
        urls = try ["alpha.txt", "beta.txt"].map { name in
            let url = directory.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }
        library = Library(
            database: try AppDatabase.inMemory(),
            store: ContentStore(paths: AppPaths(root: root.appending(path: "store"))))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func capture(_ fileURLs: [URL]? = nil, at date: Date = .now) throws -> Item {
        let entry = try #require(
            ClipboardEntry(
                ClipboardSnapshot(formats: [], fileURLs: fileURLs ?? urls, sourceApp: "com.apple.finder"), at: date))
        return try library.database.saveClipboardItem(entry.item, files: entry.files)
    }

    @Test(arguments: ["delete", "pin", "convert", "permanent"])
    func recaptureAfterRemovingMemberKeepsEveryInputFile(_ operation: String) throws {
        let original = try capture()
        let files = try library.files(in: original)
        switch operation {
        case "delete": _ = try library.database.deleteReversibly([files[0].id])
        case "pin": try library.pin(files[0], convertsReferences: true)
        case "convert": try library.convertToCopy(files[0])
        default: try library.database.deletePermanently([files[0].id])
        }

        let captured = try capture()
        #expect(captured.id != original.id)
        let exported = try library.filesForDrag(captured)
        #expect(exported.map { $0.resolvingSymlinksInPath() } == urls.map { $0.resolvingSymlinksInPath() })
        #expect(try library.files(in: original).map(\.id) == [files[1].id])
        // 旧的残缺记录还在历史中，连续复制仍应复用新的完整记录。
        #expect(try capture().id == captured.id)
        for url in urls {
            #expect(try String(contentsOf: url, encoding: .utf8) == url.lastPathComponent)
        }
    }

    @Test func renamingAndUndoingRemovalStillDeduplicateCompleteGroup() throws {
        let stack = try capture()
        let file = try library.files(in: stack)[0]
        try library.database.rename(stack.id, to: "Custom stack")
        try library.database.rename(file.id, to: "Renamed member")
        #expect(try capture().id == stack.id)
        let deletion = try library.database.deleteReversibly([file.id])
        try library.database.undoDeletion(deletion)
        #expect(try capture().id == stack.id)
        #expect(try library.filesForDrag(stack).count == 2)
    }

    @Test(arguments: ["delete", "pin", "convert"], [1, 2])
    func recapturingRemainingMembersReusesCurrentStack(_ operation: String, remainingCount: Int) throws {
        let third = root.appending(path: "gamma.txt")
        try Data("gamma.txt".utf8).write(to: third)
        let allURLs = urls + [third]
        let stack = try capture(allURLs)
        let files = try library.files(in: stack)
        let removed = Array(files.prefix(3 - remainingCount))
        var deletion: AppDatabase.Deletion?
        switch operation {
        case "delete": deletion = try library.database.deleteReversibly(removed.map(\.id))
        case "pin":
            for file in removed { try library.pin(file, convertsReferences: true) }
        default:
            for file in removed { try library.convertToCopy(file) }
        }
        let remainingURLs = Array(allURLs.suffix(remainingCount))
        let recaptured = try capture(remainingURLs)
        #expect(recaptured.id == stack.id)
        #expect(try capture(remainingURLs).id == stack.id)
        #expect(try library.database.items(in: .clipboard).filter(\.isStack).count == 1)
        #expect(try library.filesForDrag(recaptured).map(\.lastPathComponent) == remainingURLs.map(\.lastPathComponent))

        if let deletion {
            try library.database.undoDeletion(deletion)
            #expect(try capture(allURLs).id == stack.id)
            #expect(try library.filesForDrag(stack).count == 3)
        }
    }

    /// CB-05、CB-30：重新复制已经刷新堆的保留时间，脱离的成员不能仍按最初捕获时间过期。
    @Test(arguments: [false, true])
    func recapturedMemberKeepsRetentionAfterDetaching(undoPin: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let stack = try capture(at: now.addingTimeInterval(-10 * 86_400))
        #expect(try capture(at: now).id == stack.id)
        let database = library.database
        let file = try library.files(in: stack)[0]
        if undoPin {
            let memberships = try database.stackMemberships(of: [file.id])
            try library.pin(file, convertsReferences: true)
            try database.undoPinning([file], memberships: memberships)
        } else {
            try library.convertToCopy(file)
        }
        let detached = try #require(try database.item(id: file.id))
        #expect(detached.parentRowID == nil && detached.storage == .copy)
        #expect(detached.createdAt == now)
        _ = try database.trimClipboardHistory(olderThan: now.addingTimeInterval(-7 * 86_400), keepingAtMost: 5000)
        try library.cleanUp(now: now)
        #expect(try database.item(id: stack.id) != nil)
        #expect(try database.item(id: file.id) != nil)
        let stored = try #require(library.currentURL(of: detached))
        #expect(try String(contentsOf: stored, encoding: .utf8) == "alpha.txt")

        _ = try database.trimClipboardHistory(olderThan: now.addingTimeInterval(86_400), keepingAtMost: 5000)
        #expect(try database.item(id: file.id) == nil)
        #expect(try String(contentsOf: urls[0], encoding: .utf8) == "alpha.txt")
    }

    /// CB-05、ST-13：父堆已转副本时，撤销后独立的引用仍须按自己的当前文件路径去重。
    @Test(arguments: [false, true])
    func independentReferenceAfterUndoPinningDeduplicates(relocateWhilePinned: Bool) throws {
        let stack = try capture()
        let database = library.database
        let file = try library.files(in: stack)[0]
        let memberships = try database.stackMemberships(of: [file.id])
        try library.pin(file, convertsReferences: false)
        var currentURL = urls[0]
        if relocateWhilePinned {
            currentURL = root.appending(path: "relocated-alpha.txt")
            try FileManager.default.moveItem(at: urls[0], to: currentURL)
            try library.relocate(file, to: currentURL)
        }
        try library.convertToCopy(stack)
        try database.undoPinning([file], memberships: memberships)
        let independent = try #require(try database.item(id: file.id))
        #expect(independent.parentRowID == nil && independent.storage == .reference)
        #expect(try capture([currentURL]).id == file.id)
        #expect(try capture([currentURL]).id == file.id)
        #expect(try database.items(in: .clipboard).count == 2)
        #expect(
            try library.filesForDrag(independent).map { $0.resolvingSymlinksInPath() } == [
                currentURL.resolvingSymlinksInPath()
            ])
    }
}
