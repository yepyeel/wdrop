import AgentProtocol
import Darwin
import Foundation

// The helper is launched by the MCP client. It does not start the app or open its database.
signal(SIGPIPE, SIG_IGN)
run()

private func run() {
    let runtime = HelperRuntime.prepare()
    defer { runtime.cleanUp() }
    let client = AgentBridgeClient(socketURL: socketURL(for: runtime.dataDirectory))
    let output = AgentFrameWriter(descriptor: STDOUT_FILENO)
    var input = AgentFrameReader(descriptor: STDIN_FILENO)
    var session = MCPSession(serverVersion: runtime.version)

    do {
        while let frame = try input.read() {
            switch session.receive(frame) {
            case .reply(let reply):
                try output.write(reply)
            case .call(let id, let modern, let request):
                client.call(id: id, request: request) { result in
                    do {
                        try output.write(MCPSession.reply(id: id, modern: modern, result: result))
                    } catch AgentFrameError.tooLarge {
                        try? output.write(MCPSession.reply(id: id, modern: modern, result: .failure(.tooLarge)))
                    } catch {
                        // The client can close stdout during an in-flight call.
                    }
                }
            case .cancel(let id):
                client.cancel(id: id)
            case .ignore:
                break
            }
        }
    } catch AgentFrameError.tooLarge {
        try? output.write(MCPSession.rpcError(id: .null, code: -32700, message: "Message exceeds 16 MiB"))
    } catch AgentFrameError.truncated {
        try? output.write(MCPSession.rpcError(id: .null, code: -32700, message: "Incomplete message"))
    } catch {
        // Broken stdio means the MCP client disconnected.
    }
    client.close()
}

private func socketURL(for name: String?) -> URL? {
    #if DEBUG
        if let override = ProcessInfo.processInfo.environment["WDROP_MCP_SOCKET"], override.hasPrefix("/") {
            return URL(filePath: override)
        }
    #endif

    // D-69: a standalone helper has no fallback to the production data directory.
    guard let name, !name.isEmpty, !name.hasPrefix("."), !name.contains("/")
    else { return nil }
    return URL.applicationSupportDirectory
        .appending(path: name, directoryHint: .isDirectory)
        .appending(path: AgentBridgeClient.socketName)
}
