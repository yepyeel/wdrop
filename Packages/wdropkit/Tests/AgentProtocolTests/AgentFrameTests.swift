import AgentProtocol
import Foundation
import Testing

@Suite struct AgentFrameTests {
    @Test func multipleFramesInOneReadStaySeparate() throws {
        let pipe = Pipe()
        let writer = AgentFrameWriter(descriptor: pipe.fileHandleForWriting.fileDescriptor)
        try writer.write(AgentJSON.string("first\nline"))
        try writer.write(AgentJSON.string("second"))
        try pipe.fileHandleForWriting.close()

        var reader = AgentFrameReader(descriptor: pipe.fileHandleForReading.fileDescriptor)
        let first = try #require(try reader.read())
        let second = try #require(try reader.read())
        #expect(try JSONDecoder().decode(AgentJSON.self, from: first) == "first\nline")
        #expect(try JSONDecoder().decode(AgentJSON.self, from: second) == "second")
        #expect(try reader.read() == nil)
    }

    @Test func stopsBeforeReadingAnUnboundedFrame() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try writer.close()
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }

        var reader = AgentFrameReader(descriptor: input.fileDescriptor)
        do {
            _ = try reader.read()
            Issue.record("Expected the frame size limit")
        } catch AgentFrameError.tooLarge {
            // The reader rejects the frame before parsing it.
        }
    }
}
