import Darwin
import Foundation

public enum AgentFrameError: Error {
    case tooLarge
    case truncated
    case invalidSocketPath
    case system(Int32)
}

/// A bounded line reader. One caller owns it for the lifetime of a stream.
public struct AgentFrameReader {
    static let maxSize = 16 * 1024 * 1024
    private static let compactionThreshold = 64 * 1024
    private let descriptor: Int32
    private var buffer = Data()
    private var readOffset = 0
    private var scanned = 0
    private var chunk = [UInt8](repeating: 0, count: 16 * 1024)

    public init(descriptor: Int32) { self.descriptor = descriptor }

    public mutating func read() throws -> Data? {
        while true {
            if let newline = buffer[scanned...].firstIndex(of: 10) {
                guard newline - readOffset <= Self.maxSize else { throw AgentFrameError.tooLarge }
                let frame = Data(buffer[readOffset..<newline])
                readOffset = newline + 1
                scanned = readOffset
                if readOffset == buffer.count {
                    buffer.removeAll(keepingCapacity: buffer.count <= Self.compactionThreshold)
                    readOffset = 0
                    scanned = 0
                } else if readOffset >= Self.compactionThreshold {
                    buffer.removeSubrange(..<readOffset)
                    readOffset = 0
                    scanned = 0
                }
                return frame
            }
            guard buffer.count - readOffset <= Self.maxSize else { throw AgentFrameError.tooLarge }
            scanned = buffer.count
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                buffer.append(contentsOf: chunk.prefix(count))
            } else if count == 0 {
                guard readOffset == buffer.count else { throw AgentFrameError.truncated }
                return nil
            } else if errno != EINTR {
                throw AgentFrameError.system(errno)
            }
        }
    }
}

public final class AgentFrameWriter: @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()
    private let encoder = JSONEncoder()

    public init(descriptor: Int32) { self.descriptor = descriptor }

    public func write(_ message: some Encodable) throws {
        try lock.withLock {
            var frame = try encoder.encode(message)
            guard frame.count <= AgentFrameReader.maxSize else { throw AgentFrameError.tooLarge }
            frame.append(10)
            try frame.withUnsafeBytes { bytes in
                guard let start = bytes.baseAddress else { return }
                var written = 0
                while written < bytes.count {
                    let count = Darwin.write(descriptor, start.advanced(by: written), bytes.count - written)
                    if count > 0 {
                        written += count
                    } else if count == 0 || errno != EINTR {
                        throw AgentFrameError.system(count == 0 ? EPIPE : errno)
                    }
                }
            }
        }
    }
}

package enum AgentBridgeFrame: Codable, Sendable {
    case hello(version: Int)
    case ready(version: Int)
    case call(id: UUID, request: AgentToolCall)
    case result(id: UUID, response: AgentToolResult)
    case cancel(id: UUID)

    package static let version = 1
}

package struct AgentSocketAddress {
    private var address = sockaddr_un()

    package init(url: URL) throws {
        let path = url.path
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < capacity else {
            throw AgentFrameError.invalidSocketPath
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            bytes.copyBytes(from: path.utf8)
        }
    }

    package func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var value = address
        return withUnsafePointer(to: &value) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

/// Owns the descriptor until all pending reads and writes release the connection. Shutdown wakes
/// the reader without closing an fd still in use on another queue.
package final class AgentSocketConnection: Sendable {
    package let descriptor: Int32
    private let writer: AgentFrameWriter
    private let writes = DispatchQueue(label: "wdrop.agent.socket.write")

    package init(owning descriptor: Int32) {
        self.descriptor = descriptor
        writer = AgentFrameWriter(descriptor: descriptor)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 {
            _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK)
        }
        var enabled: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { Darwin.close(descriptor) }

    package static func connect(to address: AgentSocketAddress) throws -> AgentSocketConnection {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw AgentFrameError.system(errno) }
        let connection = AgentSocketConnection(owning: descriptor)
        guard address.withAddress({ Darwin.connect(descriptor, $0, $1) }) == 0 else {
            throw AgentFrameError.system(errno)
        }
        return connection
    }

    package func send(_ frame: AgentBridgeFrame, onOversizedCall: (@Sendable () -> Void)? = nil) {
        writes.async {
            do {
                try self.write(frame)
            } catch AgentFrameError.tooLarge {
                if case .call = frame, let onOversizedCall {
                    onOversizedCall()
                } else {
                    self.stop()
                }
            } catch {
                self.stop()
            }
        }
    }

    private func write(_ frame: AgentBridgeFrame) throws {
        do {
            try writer.write(frame)
        } catch AgentFrameError.tooLarge {
            guard case .result(let id, _) = frame else { throw AgentFrameError.tooLarge }
            // No bytes were written. Fail just this call and keep the other calls connected.
            try writer.write(AgentBridgeFrame.result(id: id, response: .failure(.tooLarge)))
        }
    }

    package func read(_ receive: (AgentBridgeFrame) -> Void) {
        var reader = AgentFrameReader(descriptor: descriptor)
        let decoder = JSONDecoder()
        do {
            while let frame = try reader.read() {
                receive(try decoder.decode(AgentBridgeFrame.self, from: frame))
            }
        } catch {
            stop()
        }
    }

    package func stop() { shutdown(descriptor, SHUT_RDWR) }
}
