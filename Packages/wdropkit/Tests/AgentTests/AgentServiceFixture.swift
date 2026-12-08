import Agent
import AgentProtocol
import Core
import Foundation
import Storage
import Testing
import os

@MainActor
final class AgentServiceFixture {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "agent-\(UUID())", directoryHint: .isDirectory)
    let peer = AgentPeer(key: "team:tests:fixture", signingIdentifier: "fixture", executablePath: "/bin/fixture")
    let library: Library
    nonisolated private let currentPolicy = OSAllocatedUnfairLock(initialState: AgentAccessPolicy(isEnabled: true))
    var policy: AgentAccessPolicy {
        get { currentPolicy.withLock { $0 } }
        set { currentPolicy.withLock { $0 = newValue } }
    }
    var database: AppDatabase { library.database }

    init(configureStore: (inout ContentStore) -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let opened = Library.open(at: AppPaths(root: folder.appending(path: "library")))
        try #require(opened.isStorageAvailable)
        var store = opened.store
        configureStore(&store)
        library = Library(database: opened.database, store: store)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func service() -> AgentAccessService {
        AgentAccessService(
            library: library, policy: { self.currentPolicy.withLock { $0 } },
            categoryNames: { ["invoice": ["Invoices", "发票"]] })
    }

    func allow() throws {
        let record = AgentClientRecord(
            clientKey: peer.key, displayName: "Fixture", signingIdentifier: "fixture", executablePath: nil)
        try database.noteAgentCall(record)
        try database.setAgentDecision(.allowed, for: peer.key)
    }

    func call(_ service: AgentAccessService, _ tool: AgentTool, _ args: [String: AgentJSON] = [:]) async
        -> AgentToolResult
    {
        let request = AgentToolCall(
            tool: tool, arguments: args, client: AgentClientInfo(name: "Fixture", title: nil))
        return await service.handle(peer, request)
    }

    func get(_ service: AgentAccessService, _ item: Item) async -> AgentToolResult {
        await call(service, .getItem, ["id": .string(item.id.uuidString)])
    }
}
