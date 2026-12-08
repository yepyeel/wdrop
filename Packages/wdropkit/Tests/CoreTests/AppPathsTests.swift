import Foundation
import Testing

@testable import Core

struct AppPathsTests {
    private let paths = AppPaths(root: URL(filePath: "/tmp/wdrop", directoryHint: .isDirectory))

    @Test func layoutMatchesArchitecture() {
        #expect(paths.database.path(percentEncoded: false) == "/tmp/wdrop/wdrop.sqlite")
        #expect(paths.blobs.path(percentEncoded: false) == "/tmp/wdrop/blobs/")
        #expect(paths.thumbnails.path(percentEncoded: false) == "/tmp/wdrop/thumbnails/")
        #expect(paths.outbox.path(percentEncoded: false) == "/tmp/wdrop/outbox/")
    }

    @Test func standardRootIsInApplicationSupport() {
        #expect(AppPaths.standard.root.lastPathComponent == "wdrop")
        let supportPath = URL.applicationSupportDirectory.path(percentEncoded: false)
        #expect(AppPaths.standard.root.path(percentEncoded: false).hasPrefix(supportPath))
    }

    @Test func createDirectoriesCanRunTwice() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root)

        try paths.createDirectories()
        try paths.createDirectories()

        for directory in [paths.blobs, paths.thumbnails, paths.outbox] {
            var isDirectory: ObjCBool = false
            #expect(
                FileManager.default.fileExists(atPath: directory.path(percentEncoded: false), isDirectory: &isDirectory)
            )
            #expect(isDirectory.boolValue)
        }
    }
}
