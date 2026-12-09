import Darwin
import Foundation
import Security

/// MC-33, MC-53: Sparkle removes the old executable's path. Start a private copy of the
/// signed helper before reading stdio so Security can still authenticate the running process.
struct HelperRuntime {
    private struct Metadata: Codable {
        let dataDirectory: String?
        let version: String
    }

    private static let prefix = "wdrop-mcp-runtime-"
    private static let executableName = "wdrop-mcp"
    private static let metadataName = "launch.json"

    private let metadata: Metadata
    private let directory: URL?
    var dataDirectory: String? { metadata.dataDirectory }
    var version: String { metadata.version }

    static func prepare() -> Self {
        let temporary = URL.temporaryDirectory.resolvingSymlinksInPath()
        if let directory = currentDirectory(in: temporary) {
            let data = try? Data(contentsOf: directory.appending(path: metadataName))
            let metadata = data.flatMap { try? JSONDecoder().decode(Metadata.self, from: $0) }
            return Self(metadata: metadata ?? Metadata(dataDirectory: nil, version: "0"), directory: directory)
        }

        let bundle = Bundle.main
        let metadata = Metadata(
            dataDirectory: bundle.object(forInfoDictionaryKey: "WdropDataDirectory") as? String,
            version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
        if metadata.dataDirectory != nil {
            removeExitedCopies(in: temporary)
            let source = bundle.bundleURL.appending(path: "Contents/MacOS/\(executableName)")
            try? launchCopy(of: source, in: temporary, metadata: metadata)
        }
        // A client sandbox may prevent the copy or exec. The bundled helper still serves the
        // current App with the original signature and data directory.
        return Self(metadata: metadata, directory: nil)
    }

    func cleanUp() {
        if let directory { Self.removeCopy(at: directory) }
    }

    private static func launchCopy(of source: URL, in temporary: URL, metadata: Metadata) throws {
        let manager = FileManager.default
        let directory = temporary.appending(path: prefix + "\(getpid())-\(UUID())", directoryHint: .isDirectory)
        try manager.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { removeCopy(at: directory) }
        let executable = directory.appending(path: executableName)
        try manager.copyItem(at: source, to: executable)
        guard matchesRunningSignature(executable) else { return }
        try JSONEncoder().encode(metadata).write(to: directory.appending(path: metadataName))
        let path = executable.path(percentEncoded: false)
        guard let argument = strdup(path) else { return }
        defer { free(argument) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [argument, nil]
        // exec preserves the PID, the real Agent parent, and both stdio descriptors.
        _ = path.withCString { execv($0, &arguments) }
    }

    private static func matchesRunningSignature(_ executable: URL) -> Bool {
        var running: SecCode?
        var original: SecStaticCode?
        var requirement: SecRequirement?
        var copy: SecStaticCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
            SecCodeCheckValidity(running, [], nil) == errSecSuccess,
            SecCodeCopyStaticCode(running, [], &original) == errSecSuccess, let original,
            SecCodeCopyDesignatedRequirement(original, [], &requirement) == errSecSuccess, let requirement,
            SecStaticCodeCreateWithPath(executable as CFURL, [], &copy) == errSecSuccess, let copy
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures)
        return SecStaticCodeCheckValidity(copy, flags, requirement) == errSecSuccess
    }

    private static func currentDirectory(in temporary: URL) -> URL? {
        var bytes = [CChar](repeating: 0, count: 4_096)
        var length = UInt32(bytes.count)
        guard _NSGetExecutablePath(&bytes, &length) == 0 else { return nil }
        let path = bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let executable = URL(filePath: String(decoding: path, as: UTF8.self)).resolvingSymlinksInPath()
        let directory = executable.deletingLastPathComponent()
        guard executable.lastPathComponent == executableName, ownerPID(of: directory) == getpid(),
            directory.deletingLastPathComponent().path(percentEncoded: false) == temporary.path(percentEncoded: false)
        else { return nil }
        return directory
    }

    private static func ownerPID(of directory: URL) -> pid_t? {
        let name = directory.lastPathComponent
        guard name.hasPrefix(prefix) else { return nil }
        let fields = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 1)
        guard fields.count == 2, let pid = pid_t(fields[0]), pid > 1, UUID(uuidString: String(fields[1])) != nil else {
            return nil
        }
        return pid
    }

    private static func removeExitedCopies(in temporary: URL) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        // 先只列文件名并按前缀过滤，避免对临时目录中数千个无关条目逐一 stat。
        guard let entries = try? manager.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)
        else { return }
        for entry in entries {
            guard let pid = ownerPID(of: entry), kill(pid, 0) == -1, errno == ESRCH,
                let attributes = try? entry.resourceValues(forKeys: keys),
                attributes.isDirectory == true, attributes.isSymbolicLink != true
            else { continue }
            removeCopy(at: entry)
        }
    }

    private static func removeCopy(at directory: URL) {
        let path = directory.path(percentEncoded: false)
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_uid == geteuid() else { return }
        unlinkat(descriptor, executableName, 0)
        unlinkat(descriptor, metadataName, 0)
        rmdir(path)
    }
}
