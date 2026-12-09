import Darwin
import Foundation

/// MC-54: read the interpreter's entry file from its launch arguments. The file remains unverified.
enum AgentScriptIdentity {
    static func path(of pid: pid_t, interpreter: String) -> String? {
        let preloadVariables: Set<String>
        let safeOptions: Set<String>
        switch interpreter {
        case "node":
            preloadVariables = ["NODE_OPTIONS", "NODE_PATH"]
            safeOptions = []
        case "python", "python2", "python3":
            preloadVariables = ["PYTHONPATH", "PYTHONHOME", "PYTHONUSERBASE", "PYTHONSTARTUP"]
            safeOptions = ["-B", "-E", "-I", "-s", "-S", "-u"]
        case "bun":
            preloadVariables = ["BUN_OPTIONS"]
            safeOptions = []
        case "ruby":
            preloadVariables = ["RUBYOPT", "RUBYLIB"]
            safeOptions = []
        case "perl":
            preloadVariables = ["PERL5OPT", "PERL5LIB", "PERLLIB"]
            safeOptions = []
        case "php":
            preloadVariables = ["PHPRC", "PHP_INI_SCAN_DIR"]
            safeOptions = []
        default:
            return nil
        }

        guard
            let launch = launchArguments(
                for: pid, safeOptions: safeOptions, preloadVariables: preloadVariables.union(["DYLD_INSERT_LIBRARIES"]))
        else { return nil }
        let path: String
        if launch.file.hasPrefix("/") {
            path = launch.file
        } else {
            // Current cwd alone could point to a different script after the process has changed directories.
            guard interpreter != "bun" || launch.file.contains("/"),
                let directory = launch.directory, directory.hasPrefix("/"),
                let original = canonicalPath(directory), original == workingDirectory(of: pid).flatMap(canonicalPath)
            else { return nil }
            path = original + "/" + launch.file
        }
        guard let resolved = canonicalPath(path),
            (try? URL(filePath: resolved).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        if interpreter == "node",
            ["npm-cli.js", "npx-cli.js"].contains(URL(filePath: resolved).lastPathComponent)
        {
            return nil
        }
        return resolved
    }

    private static func launchArguments(
        for pid: pid_t, safeOptions: Set<String>, preloadVariables: Set<String>
    ) -> (file: String, directory: String?)? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        let mibCount = UInt32(mib.count)
        var size = 0
        guard sysctl(&mib, mibCount, nil, &size, nil, 0) == 0, (5...1_048_576).contains(size) else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let result = bytes.withUnsafeMutableBytes {
            sysctl(&mib, mibCount, $0.baseAddress, &size, nil, 0)
        }
        let headerSize = MemoryLayout<Int32>.size
        guard result == 0, size > headerSize, size <= bytes.count else { return nil }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 1, count < size - headerSize else { return nil }

        var cursor = headerSize
        func nextField() -> ArraySlice<UInt8>? {
            guard cursor < size, let end = bytes[cursor..<size].firstIndex(of: 0) else { return nil }
            let field = bytes[cursor..<end]
            cursor = end + 1
            return field
        }
        // KERN_PROCARGS2 places the executable path and padding before argv.
        guard let executable = nextField(), !executable.isEmpty else { return nil }
        while cursor < size, bytes[cursor] == 0 { cursor += 1 }
        guard let program = nextField(), !program.isEmpty else { return nil }
        var file: String?
        var optionsEnded = false
        for _ in 1..<count {
            guard let field = nextField() else { return nil }
            if file != nil { continue }
            guard let argument = String(bytes: field, encoding: .utf8), !argument.isEmpty else { return nil }
            if !optionsEnded, argument == "--" {
                optionsEnded = true
            } else if optionsEnded || !safeOptions.contains(argument) {
                guard !argument.hasPrefix("-") else { return nil }
                file = argument
            }
        }
        guard let file else { return nil }

        let preloadBytes = preloadVariables.map { Array($0.utf8) }
        let pwdBytes: [UInt8] = [0x50, 0x57, 0x44]  // "PWD"
        var directory: String?
        while let field = nextField(), !field.isEmpty {
            guard let separator = field.firstIndex(of: 61) else { continue }  // "="
            let nameSlice = field[..<separator]
            let value = field[field.index(after: separator)...]
            if !value.isEmpty, preloadBytes.contains(where: { nameSlice.elementsEqual($0) }) {
                return nil
            }
            if nameSlice.elementsEqual(pwdBytes) {
                directory = String(bytes: value, encoding: .utf8)
            }
        }
        return (file, directory)
    }

    private static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
            String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
        }
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = path.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }
}
