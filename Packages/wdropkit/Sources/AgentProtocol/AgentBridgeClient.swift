import Foundation

/// The helper connects on the first tool call and reconnects on demand after an app restart (MC-33).
public final class AgentBridgeClient: @unchecked Sendable {
    public static let socketName = "agent.sock"

    private struct Pending: Sendable {
        let requestID: AgentJSON
        let reply: @Sendable (AgentToolResult) -> Void
    }

    private let socketURL: URL?
    private let queue = DispatchQueue(label: "wdrop.agent.client")
    // Access connection state only on queue.
    private var connection: AgentSocketConnection?
    private var ready = false
    private var pending: [UUID: Pending] = [:]

    public init(socketURL: URL?) {
        self.socketURL = socketURL
    }

    deinit { connection?.stop() }

    public func call(id: AgentJSON, request: AgentToolCall, reply: @escaping @Sendable (AgentToolResult) -> Void) {
        queue.async { [self] in
            guard !self.pending.values.contains(where: { $0.requestID == id }) else { return }
            guard self.pending.count < 64 else {
                reply(.failure(.rateLimited, retryAfter: 1))
                return
            }
            guard let connection = self.connectIfNeeded() else {
                reply(.failure(.unavailable))
                return
            }
            let bridgeID = UUID()
            self.pending[bridgeID] = Pending(requestID: id, reply: reply)
            connection.send(.call(id: bridgeID, request: request)) { [weak self] in
                self?.queue.async { [weak self] in
                    self?.pending.removeValue(forKey: bridgeID)?.reply(.failure(.tooLarge))
                }
            }
        }
    }

    public func cancel(id: AgentJSON) {
        queue.async {
            guard let bridgeID = self.pending.first(where: { $0.value.requestID == id })?.key else { return }
            self.pending.removeValue(forKey: bridgeID)
            self.connection?.send(.cancel(id: bridgeID))
        }
    }

    public func close() {
        queue.async {
            guard let connection = self.connection else { return }
            self.disconnect(connection)
        }
    }

    private func connectIfNeeded() -> AgentSocketConnection? {
        if let connection { return connection }
        guard let socketURL,
            let address = try? AgentSocketAddress(url: socketURL),
            let socket = try? AgentSocketConnection.connect(to: address)
        else { return nil }
        connection = socket
        socket.send(.hello(version: AgentBridgeFrame.version))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            socket.read { frame in
                self?.queue.async { [weak self] in self?.receive(frame, from: socket) }
            }
            self?.queue.async { [weak self] in self?.disconnect(socket) }
        }
        return socket
    }

    private func receive(_ frame: AgentBridgeFrame, from socket: AgentSocketConnection) {
        guard connection === socket else { return }
        switch frame {
        case .ready(let version) where !ready && version == AgentBridgeFrame.version:
            ready = true
        case .result(let id, let response) where ready:
            pending.removeValue(forKey: id)?.reply(response)
        default:
            disconnect(socket)
        }
    }

    private func disconnect(_ socket: AgentSocketConnection) {
        guard connection === socket else { return }
        connection = nil
        ready = false
        socket.stop()
        let callbacks = pending.values
        pending.removeAll()
        for callback in callbacks {
            callback.reply(.failure(.unavailable))
        }
    }
}
