import AgentProtocol
import Core
import Foundation
import Storage

/// D-11, D-69: an Agent may receive an outbox copy or an explicit external reference.
struct AgentFileRules {
    let paths: AppPaths
    private static let protectedLocations =
        (ContentStore.protectedPrefixes.map { String($0.dropLast()) }
        + ["/dev", "/private/etc", "/private/var/db", "/private/var/root"])
        .map { canonicalPath(URL(filePath: $0)).lowercased() }

    func importURL(_ path: String, store: ContentStore) throws -> URL {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw AgentToolError.invalidArgument }
        try Task.checkCancellation()
        let resolved = try store.resolve(URL(filePath: path))
        try validateImportLocation(resolved)
        return resolved
    }

    func validateImport(_ url: URL) throws {
        try validateImportLocation(url)
        try requireReadableFileOrDirectory(url)
        try validateDirectory(url, forImport: true)
    }

    private func validateImportLocation(_ url: URL) throws {
        let path = Self.canonicalPath(url).lowercased()
        if isPrivate(url)
            || Self.protectedLocations.contains(where: { root in
                return Self.contains(path, in: root) || Self.contains(root, in: path)
            })
        {
            throw AgentToolError.invalidArgument
        }
    }

    private func requireReadableFileOrDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        guard values.isRegularFile == true || values.isDirectory == true else { throw AgentToolError.invalidArgument }
        guard FileManager.default.isReadableFile(atPath: url.path(percentEncoded: false)) else {
            throw AgentToolError.fileUnavailable
        }
    }

    func isPrivate(_ url: URL) -> Bool {
        let standard = AppPaths.standard.root
        let name = standard.lastPathComponent
        let suffix = ["-dev", "-beta"].first(where: name.hasSuffix)
        let product = String(name.dropLast(suffix?.count ?? 0))
        let parent = standard.deletingLastPathComponent()
        let roots = [paths.root] + [product, product + "-dev", product + "-beta"].map { parent.appending(path: $0) }
        let resolved = Self.canonicalPath(url).lowercased()
        return roots.contains { root in
            let path = Self.canonicalPath(root).lowercased()
            return Self.contains(resolved, in: path) || Self.contains(path, in: resolved)
        }
    }

    /// A directory export must not turn a link inside it into access to a separate item.
    func validateDirectory(_ url: URL) throws {
        try validateDirectory(url, forImport: false)
    }

    private func validateDirectory(_ url: URL, forImport: Bool) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard try url.resourceValues(forKeys: keys).isDirectory == true else { return }
        let root = Self.canonicalPath(url)
        var failed = false
        guard
            let entries = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: Array(keys),
                errorHandler: { _, _ in
                    failed = true
                    return false
                })
        else { throw AgentToolError.fileUnavailable }
        for case let entry as URL in entries {
            try Task.checkCancellation()
            if try entry.resourceValues(forKeys: keys).isSymbolicLink == true {
                entries.skipDescendants()
                let link = try FileManager.default.destinationOfSymbolicLink(atPath: entry.path(percentEncoded: false))
                let target =
                    link.hasPrefix("/")
                    ? URL(filePath: link)
                    : entry.deletingLastPathComponent().appending(path: link)
                guard Self.contains(Self.canonicalPath(target), in: root) else { throw AgentToolError.needsUser }
            } else if forImport {
                try requireReadableFileOrDirectory(entry)
            }
        }
        if failed { throw AgentToolError.fileUnavailable }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
    }

    private static func contains(_ path: String, in directory: String) -> Bool {
        path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
    }
}
