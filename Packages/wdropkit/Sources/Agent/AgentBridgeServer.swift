import AgentProtocol
import Darwin
import Foundation

/// Identity derived from the process that launched the helper. Reported MCP names are separate.
public struct AgentPeer: Sendable {
    public let key: String
    public let signingIdentifier: String?
    public let executablePath: String
    package let sessionApproval: AgentSessionApproval?

    public init(key: String, signingIdentifier: String?, executablePath: String) {
        self.key = key
        self.signingIdentifier = signingIdentifier
        self.executablePath = executablePath
        sessionApproval = nil
    }

    package init(key: String, executablePath: String, sessionApproval: AgentSessionApproval) {
        self.key = key
        signingIdentifier = nil
        self.executablePath = executablePath
        self.sessionApproval = sessionApproval
    }
}

/// The main app owns the listener and the lifetime of every in-flight tool call (MC-01, MC-31).
public final class AgentBridgeServer: @unchecked Sendable {
    public typealias AuthorizePeer = @Sendable (Int32) -> AgentPeer?
    public typealias HandleCall = @Sendable (AgentPeer, AgentToolCall) async -> AgentToolResult

    private struct SocketFile: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Listener {
        let id: UUID
        let source: any DispatchSourceRead
        let file: SocketFile
    }

    private struct Session {
        let connection: AgentSocketConnection
        var peer: AgentPeer?
        var ready = false
        var calls: [UUID: Task<Void, Never>] = [:]
    }

    private let socketURL: URL
    private let authorize: AuthorizePeer
    private let connectionsChanged: @Sendable () -> Void
    private let handle: HandleCall
    private let queue = DispatchQueue(label: "wdrop.agent.listener")

    // The listener, its socket file, and sessions are serialized on queue.
    private var listener: Listener?
    private var sessions: [UUID: Session] = [:]
    private var suspended = false
    private var runningCalls = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        socketURL: URL, authorize: @escaping AuthorizePeer,
        connectionsChanged: @escaping @Sendable () -> Void = {}, handle: @escaping HandleCall
    ) {
        self.socketURL = socketURL
        self.authorize = authorize
        self.connectionsChanged = connectionsChanged
        self.handle = handle
    }

    deinit {
        stopOnQueue()
    }

    public func start() throws {
        try queue.sync { try startOnQueue() }
    }

    public func stop() {
        queue.sync { stopOnQueue() }
    }

    public var connectionCount: Int {
        queue.sync { Set(sessions.values.filter(\.ready).compactMap { $0.peer?.key }).count }
    }

    public func cancelCalls(for key: String) {
        queue.async {
            for (sessionID, session) in self.sessions where session.peer?.key == key {
                self.sessions[sessionID]?.calls.removeAll()
                for (id, call) in session.calls {
                    call.cancel()
                    session.connection.send(.result(id: id, response: .failure(.accessDenied)))
                }
            }
        }
    }

    /// UP-05: let accepted calls finish while rejecting new ones before an update relaunch.
    public func suspendAndDrain() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.suspended = true
                self.drainWaiters.append(continuation)
                self.resumeDrainedWaiters()
            }
        }
    }

    public func resumeAcceptingCalls() {
        queue.async { self.suspended = false }
    }

    private func startOnQueue() throws {
        guard listener == nil else { return }
        let address = try AgentSocketAddress(url: socketURL)
        try removeStaleSocket(at: address)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw AgentFrameError.system(errno) }
        var file: SocketFile?
        var started = false
        defer {
            if !started {
                Darwin.close(descriptor)
                if let file { removeSocket(ifMatching: file) }
            }
        }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1,
            fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1,
            address.withAddress({ bind(descriptor, $0, $1) }) == 0
        else { throw AgentFrameError.system(errno) }

        file = try socketFile()
        guard let file else { throw AgentFrameError.system(ENOENT) }
        guard chmod(socketURL.path, 0o600) == 0, listen(descriptor, 16) == 0 else {
            throw AgentFrameError.system(errno)
        }

        let id = UUID()
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptConnections(on: descriptor, listenerID: id) }
        source.setCancelHandler { Darwin.close(descriptor) }
        listener = Listener(id: id, source: source, file: file)
        suspended = false
        started = true
        source.resume()
    }

    private func stopOnQueue() {
        if let listener {
            self.listener = nil
            listener.source.cancel()
            removeSocket(ifMatching: listener.file)
        }
        for id in Array(sessions.keys) {
            disconnect(id)
        }
    }

    private func acceptConnections(on descriptor: Int32, listenerID: UUID) {
        guard listener?.id == listenerID else { return }
        for _ in 0..<16 {
            let peerDescriptor = accept(descriptor, nil, nil)
            guard peerDescriptor >= 0 else {
                if errno == EINTR { continue }
                return
            }
            guard sessions.count < 32 else {
                Darwin.close(peerDescriptor)
                continue
            }
            let id = UUID()
            let connection = AgentSocketConnection(owning: peerDescriptor)
            sessions[id] = Session(connection: connection)
            let authorize = self.authorize
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                if let peer = authorize(connection.descriptor) {
                    self?.queue.sync { self?.sessions[id]?.peer = peer }
                    connection.read { frame in
                        self?.queue.sync { self?.receive(frame, sessionID: id) }
                    }
                }
                self?.queue.async { [weak self] in self?.disconnect(id) }
            }
        }
    }

    private func receive(_ frame: AgentBridgeFrame, sessionID: UUID) {
        guard let session = sessions[sessionID], let peer = session.peer else { return }
        switch frame {
        case .hello(let version) where !session.ready && version == AgentBridgeFrame.version:
            sessions[sessionID]?.ready = true
            session.connection.send(.ready(version: AgentBridgeFrame.version))
            connectionsChanged()
        case .call(let id, let request) where session.ready:
            guard session.calls[id] == nil else { return }
            guard !suspended else {
                session.connection.send(.result(id: id, response: .failure(.unavailable)))
                return
            }
            guard session.calls.count < 64 else {
                session.connection.send(.result(id: id, response: .failure(.rateLimited, retryAfter: 1)))
                return
            }
            let handle = self.handle
            runningCalls += 1
            sessions[sessionID]?.calls[id] = Task { [weak self] in
                let response = await handle(peer, request)
                self?.queue.async { [weak self] in self?.complete(id, sessionID: sessionID, response: response) }
            }
        case .cancel(let id) where session.ready:
            sessions[sessionID]?.calls.removeValue(forKey: id)?.cancel()
        default:
            disconnect(sessionID)
        }
    }

    private func complete(_ id: UUID, sessionID: UUID, response: AgentToolResult) {
        runningCalls -= 1
        defer { resumeDrainedWaiters() }
        guard sessions[sessionID]?.calls.removeValue(forKey: id) != nil else { return }
        sessions[sessionID]?.connection.send(.result(id: id, response: response))
    }

    private func disconnect(_ id: UUID) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.connection.stop()
        for call in session.calls.values {
            call.cancel()
        }
        if session.ready { connectionsChanged() }
    }

    private func resumeDrainedWaiters() {
        guard runningCalls == 0 else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func socketFile() throws -> SocketFile? {
        var info = stat()
        guard lstat(socketURL.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw AgentFrameError.system(errno)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK), info.st_uid == geteuid() else {
            throw AgentFrameError.system(EADDRINUSE)
        }
        return SocketFile(device: info.st_dev, inode: info.st_ino)
    }

    private func removeStaleSocket(at address: AgentSocketAddress) throws {
        guard let file = try socketFile() else { return }
        do {
            let existing = try AgentSocketConnection.connect(to: address)
            existing.stop()
            throw AgentFrameError.system(EADDRINUSE)
        } catch AgentFrameError.system(let code) where code == ECONNREFUSED || code == ENOENT {
            removeSocket(ifMatching: file)
        }
    }

    private func removeSocket(ifMatching file: SocketFile) {
        if (try? socketFile()) == file {
            unlink(socketURL.path)
        }
    }
}
