import Foundation

enum AgentSetupCommands {
    static var path: String {
        Bundle.main.bundleURL.appending(path: "Contents/MacOS/wdrop-mcp").path(percentEncoded: false)
    }

    static var name: String {
        Bundle.main.object(forInfoDictionaryKey: "WdropDataDirectory") as? String ?? AppInfo.name
    }

    static func command(for client: AgentSetupClient) -> String {
        let arguments = client.addArguments(name: quote(name), helper: quote(path))
        return ([client.rawValue] + arguments).joined(separator: " ")
    }

    static var json: String {
        let config = ["mcpServers": [name: ["command": path]]]
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// MC-07: the desktop extension launches the signed helper in the current App bundle.
enum AgentDesktopInstaller {
    @concurrent
    static func write(to destination: URL, name: String, version: String, description: String, helper: String)
        async throws
    {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }

        let launcher = "launch-wdrop"
        let manifest: [String: Any] = [
            "manifest_version": "0.3",
            "name": name,
            "display_name": name,
            "version": version.isEmpty ? "1.0.0" : version,
            "description": description,
            "author": ["name": "wdrop"],
            "compatibility": ["platforms": ["darwin"]],
            "server": [
                "type": "binary",
                "entry_point": launcher,
                "mcp_config": ["command": "${__dirname}/\(launcher)", "args": [] as [String]],
            ],
        ]
        let metadata = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try metadata.write(to: root.appending(path: "manifest.json"))
        let script = root.appending(path: launcher)
        try Data("#!/bin/sh\nexec \(AgentSetupCommands.quote(helper))\n".utf8).write(to: script)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path(percentEncoded: false))

        let archive = "installer.mcpb"
        let zip = Process()
        zip.executableURL = URL(filePath: "/usr/bin/zip")
        zip.currentDirectoryURL = root
        zip.arguments = ["-q", "-X", archive, "manifest.json", launcher]
        zip.standardOutput = FileHandle.nullDevice
        zip.standardError = FileHandle.nullDevice
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        let bundle = try Data(contentsOf: root.appending(path: archive))
        try bundle.write(to: destination, options: .atomic)
    }
}
