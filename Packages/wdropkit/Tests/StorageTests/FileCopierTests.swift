import Darwin
import Foundation
import Testing

@testable import Storage

/// ST-22、ST-52、PRD-02 §12：exFAT 的 AppleDouble 伴随文件及复制失败后的文件保护。
struct FileCopierTests {
    private final class Fixture {
        let root = URL.temporaryDirectory.appending(path: "wdrop-file-copy-\(UUID())")
        var source: URL { root.appending(path: "Source") }
        var destination: URL { root.appending(path: "Destination") }

        init() throws {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ name: String, data: Data = Data("payload".utf8)) throws -> URL {
            let url = source.appending(path: name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        }

        var temporaryCopies: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
                .filter { $0.hasPrefix(".wdrop-copy-") }
        }
    }

    private func setAttribute(_ name: String, value: Data, on file: URL) throws {
        let result = value.withUnsafeBytes { setxattr(file.path, name, $0.baseAddress, value.count, 0, 0) }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func attribute(_ name: String, on file: URL) throws -> Data {
        let size = getxattr(file.path, name, nil, 0, 0, 0)
        guard size >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { getxattr(file.path, name, $0.baseAddress, size, 0, 0) }
        guard result == size else { throw POSIXError(.EIO) }
        return data
    }

    private func packMetadata(of file: URL, to sidecar: URL? = nil) throws -> URL {
        let sidecar = sidecar ?? file.deletingLastPathComponent().appending(path: "._" + file.lastPathComponent)
        guard copyfile(file.path, sidecar.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_METADATA)) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return sidecar
    }

    @Test(arguments: [false, true])
    func pairedAppleDoubleIsRestoredAsMetadata(allowsCloning: Bool) throws {
        let f = try Fixture()
        let file = try f.file("中文 子目录/文件 #1.txt")
        let folder = file.deletingLastPathComponent()
        let payload = try f.file("second.bin", data: Data(repeating: 0x5a, count: 8 << 20))
        let values: [(String, Data)] = [
            ("com.example.wdrop", Data("metadata".utf8)),
            ("com.apple.ResourceFork", Data("resource fork".utf8)),
            ("com.apple.quarantine", Data("0081;00000000;wdrop;".utf8)),
        ]
        for (name, value) in values { try setAttribute(name, value: value, on: file) }
        try setAttribute("com.example.wdrop", value: Data("folder metadata".utf8), on: folder)
        let fileSidecar = try packMetadata(of: file)
        let folderSidecar = try packMetadata(of: folder)
        let originalSidecar = try Data(contentsOf: fileSidecar)
        // 模拟伴随文件被带到 APFS 后，只有 AppleDouble 中还保留的元数据；不能直接跳过 ._*。
        for (name, _) in values { #expect(removexattr(file.path, name, 0) == 0) }
        #expect(removexattr(folder.path, "com.example.wdrop", 0) == 0)
        let modified = Date(timeIntervalSince1970: 1_000)
        for url in [file, folder, f.source] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        let progress = Progress(totalUnitCount: ContentStore.byteSize(of: f.source))

        try FileCopier.copy(
            f.source, to: f.destination, bytes: progress.totalUnitCount,
            allowsCloning: allowsCloning, progress: progress)

        let output = f.destination.appending(path: "中文 子目录/文件 #1.txt")
        #expect(try Data(contentsOf: output) == Data(contentsOf: file))
        #expect(try Data(contentsOf: f.destination.appending(path: "second.bin")) == Data(contentsOf: payload))
        for (name, value) in values {
            let restored = try attribute(name, on: output)
            if name == "com.apple.quarantine" {
                // copyfile 会规范化隔离记录的时间和来源，安全标记必须保留。
                #expect(String(decoding: restored, as: UTF8.self).hasPrefix("0081;"))
            } else {
                #expect(restored == value, "\(name)")
            }
        }
        #expect(
            try attribute("com.example.wdrop", on: output.deletingLastPathComponent()) == Data("folder metadata".utf8))
        #expect(try Data(contentsOf: fileSidecar) == originalSidecar)
        #expect(FileManager.default.fileExists(atPath: folderSidecar.path))
        #expect(!FileManager.default.fileExists(atPath: f.destination.appending(path: "中文 子目录/._文件 #1.txt").path))
        #expect(progress.fractionCompleted == 1)
        #expect(f.temporaryCopies.isEmpty)
        for url in [output, output.deletingLastPathComponent(), f.destination] {
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == modified)
        }
    }

    @Test func ordinaryAndOrphanDotUnderscoreFilesArePreserved() throws {
        let f = try Fixture()
        _ = try f.file("ordinary")
        let ordinary = try f.file("._ordinary", data: Data("user file, not metadata".utf8))
        let source = try f.file("source")
        let orphan = try packMetadata(of: source, to: f.source.appending(path: "._orphan"))
        let parentName = try packMetadata(of: source, to: f.source.appending(path: "._.."))
        let link = f.source.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let linkSidecar = try packMetadata(of: source, to: f.source.appending(path: "._link"))

        try FileCopier.copy(f.source, to: f.destination, bytes: 1, progress: nil)

        for file in [ordinary, orphan, parentName, linkSidecar] {
            #expect(
                try Data(contentsOf: f.destination.appending(path: file.lastPathComponent)) == Data(contentsOf: file))
        }
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: f.destination.appending(path: "link").path)
                == source.path)
        // 单独复制伴随文件时，它就是用户选择的正文，不能改写成同级文件的元数据。
        let single = f.root.appending(path: "Single")
        try FileCopier.copy(linkSidecar, to: single, bytes: 1, progress: nil)
        #expect(try Data(contentsOf: single) == Data(contentsOf: linkSidecar))
    }

    @Test(arguments: ["file", "directory", "dangling symlink"])
    func existingDestinationIsNeverChanged(kind: String) throws {
        let f = try Fixture()
        let file = try f.file("payload")
        if kind == "file" {
            try Data("keep".utf8).write(to: f.destination)
        } else if kind == "directory" {
            try FileManager.default.createDirectory(at: f.destination, withIntermediateDirectories: false)
            try Data("keep".utf8).write(to: f.destination.appending(path: "keep"))
        } else {
            try FileManager.default.createSymbolicLink(
                at: f.destination, withDestinationURL: f.root.appending(path: "missing"))
        }

        #expect(throws: POSIXError(.EEXIST)) {
            try FileCopier.copy(file, to: f.destination, bytes: 7, progress: nil)
        }

        if kind == "dangling symlink" {
            #expect(
                try FileManager.default.destinationOfSymbolicLink(atPath: f.destination.path)
                    == f.root.appending(path: "missing").path)
        } else {
            let kept = kind == "file" ? f.destination : f.destination.appending(path: "keep")
            #expect(try Data(contentsOf: kept) == Data("keep".utf8))
        }
        #expect(f.temporaryCopies.isEmpty)
    }

    @Test(arguments: [false, true])
    func conflictDuringCopyRemovesOnlyOwnedTemporaryContent(internalConflict: Bool) throws {
        let f = try Fixture()
        let data = Data(repeating: 0x6b, count: 8 << 20)
        let sources = try [f.file("first.bin", data: data), f.file("second.bin", data: data)]
        let progress = Progress(totalUnitCount: Int64(data.count * 2))
        let root = f.root
        let destination = f.destination
        let observation = progress.observe(\.completedUnitCount) { progress, _ in
            guard progress.completedUnitCount > 0 else { return }
            do {
                if internalConflict {
                    // 在第一份文件复制过程中制造第二份的 EEXIST，模拟内部伴随文件冲突。
                    let name = try FileManager.default.contentsOfDirectory(atPath: root.path)
                        .first { $0.hasPrefix(".wdrop-copy-") }
                    if let name {
                        let staged = root.appending(path: name).appending(path: "Destination")
                        for name in ["first.bin", "second.bin"] {
                            let path = staged.appending(path: name)
                            if !FileManager.default.fileExists(atPath: path.path) {
                                try Data("collision".utf8).write(to: path)
                            }
                        }
                    }
                } else if !FileManager.default.fileExists(atPath: destination.path) {
                    // 复制开始后另一个程序抢先建立最终目标，发布时也不能覆盖。
                    try Data("keep concurrent file".utf8).write(to: destination)
                }
            } catch { Issue.record(error) }
        }

        #expect(throws: (any Error).self) {
            try FileCopier.copy(
                f.source, to: f.destination, bytes: progress.totalUnitCount,
                allowsCloning: false, progress: progress)
        }

        withExtendedLifetime(observation) {}
        #expect(f.temporaryCopies.isEmpty)
        if internalConflict {
            #expect(!FileManager.default.fileExists(atPath: f.destination.path))
        } else {
            #expect(try Data(contentsOf: f.destination) == Data("keep concurrent file".utf8))
        }
        for file in sources { #expect(try Data(contentsOf: file) == data) }
    }

    @Test func cancelledFolderCopyLeavesNoPartialDirectory() throws {
        let f = try Fixture()
        let data = Data(repeating: 0x3c, count: 8 << 20)
        let file = try f.file("nested/payload", data: data)
        let progress = Progress(totalUnitCount: Int64(data.count))
        let observation = progress.observe(\.completedUnitCount) { progress, _ in
            if progress.completedUnitCount > 0 { progress.cancel() }
        }

        #expect(throws: CancellationError.self) {
            try FileCopier.copy(
                f.source, to: f.destination, bytes: progress.totalUnitCount,
                allowsCloning: false, progress: progress)
        }

        withExtendedLifetime(observation) {}
        #expect(!FileManager.default.fileExists(atPath: f.destination.path))
        #expect(f.temporaryCopies.isEmpty)
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func corruptMetadataDoesNotPublishAnIncompleteCopy() throws {
        let f = try Fixture()
        let source = try f.file("payload")
        let corrupt = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        let sidecar = try f.file("._payload", data: corrupt)

        #expect(throws: (any Error).self) {
            try FileCopier.copy(f.source, to: f.destination, bytes: 7, progress: nil)
        }

        #expect(!FileManager.default.fileExists(atPath: f.destination.path))
        #expect(f.temporaryCopies.isEmpty)
        #expect(try Data(contentsOf: sidecar) == corrupt)
        #expect(try Data(contentsOf: source) == Data("payload".utf8))
    }
}
