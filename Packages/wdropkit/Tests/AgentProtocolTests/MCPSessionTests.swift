import AgentProtocol
import Foundation
import Testing

private let modernMetadata: AgentJSON = [
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientInfo": ["name": "Claude Code", "version": "2.1.319"],
    "io.modelcontextprotocol/clientCapabilities": [:],
]

@Suite struct MCPSessionTests {
    @Test(arguments: ["2025-06-18", "2025-11-25"])
    func legacyClientsNegotiateAndListTools(version: String) throws {
        var session = MCPSession(serverVersion: "0.1.0")
        let initialized = try reply(
            session.receive(
                frame(
                    "initialize", id: .integer(1),
                    params: [
                        "protocolVersion": .string(version), "clientInfo": ["name": "codex"],
                    ])))
        #expect(initialized["result"]?["protocolVersion"] == .string(version))
        #expect(initialized["result"]?["resultType"] == nil)
        let tools = try reply(session.receive(frame("tools/list", id: .integer(2))))["result"]?["tools"]?.array
        #expect(tools?.compactMap { $0["name"]?.string } == AgentTool.allCases.map(\.rawValue))
        #expect(tools?.first?["annotations"]?["readOnlyHint"] == true)
        #expect(tools?.first(where: { $0["name"] == "add_to_shelf" })?["annotations"]?["destructiveHint"] == false)
    }

    @Test func modernDiscoveryAndCallUseRequestMetadata() throws {
        var session = MCPSession(serverVersion: "0.1.0")
        let discover = try reply(
            session.receive(frame("server/discover", id: "discover", params: ["_meta": modernMetadata])))
        #expect(discover["result"]?["resultType"] == "complete")
        #expect(discover["result"]?["supportedVersions"] == ["2026-07-28"])
        #expect(discover["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "wdrop")

        // Each modern request can be sent without an initialization handshake.
        var fresh = MCPSession(serverVersion: "0.1.0")
        let action = fresh.receive(
            try frame(
                "tools/call", id: "search",
                params: [
                    "_meta": modernMetadata, "name": "search_items", "arguments": ["query": "发票"],
                ]))
        guard case .call(let id, let modern, let call) = action else {
            Issue.record("Expected a tool call")
            return
        }
        #expect(id == "search")
        #expect(modern)
        #expect(call.client.name == "Claude Code")
        #expect(call.tool == .searchItems)
        #expect(call.arguments["query"] == "发票")
    }

    @Test func unknownVersionsAndMalformedRequestsAreRejected() throws {
        var session = MCPSession(serverVersion: "0.1.0")
        let unsupported = try reply(
            session.receive(
                frame(
                    "tools/list", id: "unsupported",
                    params: [
                        "_meta": ["io.modelcontextprotocol/protocolVersion": "2099-01-01"]
                    ])))
        #expect(unsupported["error"]?["code"]?.int == -32022)
        #expect(unsupported["error"]?["data"]?["requested"] == "2099-01-01")
        let invalid = try reply(session.receive(Data("{".utf8)))
        #expect(invalid["error"]?["code"]?.int == -32700)
        let invalidArguments = try reply(
            session.receive(
                frame(
                    "tools/call", id: "bad",
                    params: [
                        "_meta": modernMetadata, "name": "get_item", "arguments": true,
                    ])))
        #expect(invalidArguments["error"]?["code"]?.int == -32602)
    }

    @Test func cancellationAndResponsesPreserveLargeRequestIDs() throws {
        let id = AgentJSON.integer(9_007_199_254_740_993)
        var session = MCPSession(serverVersion: "0.1.0")
        guard
            case .cancel(let cancelled) = session.receive(
                try frame("notifications/cancelled", params: ["requestId": id]))
        else {
            Issue.record("Expected a cancellation")
            return
        }
        #expect(cancelled == id)
        let response = MCPSession.reply(id: id, modern: true, result: .failure(.unavailable))
        #expect(response["id"] == id)
        #expect(response["result"]?["isError"] == true)
        #expect(response["result"]?["structuredContent"]?["error"]?["code"] == "unavailable")
    }

    @Test func userContentIsMarkedAndImageUsesMCPContent() {
        let image = AgentToolResult.Image(data: Data([1, 2, 3]), mimeType: "image/png")
        let response = MCPSession.reply(id: "read", modern: false, result: .success(["text": "fixture"], image: image))
        let result = response["result"]
        #expect(result?["isError"] == false)
        #expect(result?["structuredContent"]?["untrusted_content"] == true)
        #expect(result?["content"]?.array?.last?["type"] == "image")
        #expect(result?["content"]?.array?.last?["data"] == "AQID")
    }

    private func frame(_ method: String, id: AgentJSON? = nil, params: AgentJSON = [:]) throws -> Data {
        var message: [String: AgentJSON] = ["jsonrpc": "2.0", "method": .string(method), "params": params]
        message["id"] = id
        return try JSONEncoder().encode(message)
    }

    private func reply(_ action: MCPSession.Action) throws -> AgentJSON {
        if case .reply(let response) = action { return response }
        throw CocoaError(.coderInvalidValue)
    }
}
