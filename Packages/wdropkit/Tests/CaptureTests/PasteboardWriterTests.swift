import AppKit
import Core
import Testing

@testable import Capture

struct PasteboardWriterTests {
    @Test func writesStringWithSourceMarker() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        PasteboardWriter.writeString("hello", to: pasteboard, sourceBundleID: "com.example.wdrop")

        #expect(pasteboard.string(forType: .string) == "hello")
        #expect(PasteboardWriter.isWritten(by: "com.example.wdrop", in: pasteboard))
        #expect(!PasteboardWriter.isWritten(by: "com.example.other", in: pasteboard))
    }

    @Test func replacesPreviousContent() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("<b>old</b>", forType: .html)

        PasteboardWriter.writeString("new", to: pasteboard, sourceBundleID: "com.example.wdrop")

        #expect(pasteboard.string(forType: .html) == nil)
        #expect(pasteboard.string(forType: .string) == "new")
    }

    @Test func contentFromOtherAppsIsNotMarked() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("copied elsewhere", forType: .string)

        #expect(!PasteboardWriter.isWritten(by: "com.example.wdrop", in: pasteboard))
    }
}

struct PasteboardWriterRepresentationTests {
    @Test func writesEveryRepresentationBack() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        PasteboardWriter.write(
            [
                .init(itemIndex: 0, type: "public.html", data: Data("<b>a</b>".utf8)),
                .init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("a".utf8)),
                .init(itemIndex: 1, type: "public.utf8-plain-text", data: Data("b".utf8)),
            ], to: pasteboard, sourceBundleID: "com.example.wdrop")

        let items = pasteboard.pasteboardItems ?? []
        #expect(items.count == 2)
        #expect(items.first?.string(forType: .html) == "<b>a</b>")
        #expect(items.last?.string(forType: .string) == "b")
        #expect(PasteboardWriter.isWritten(by: "com.example.wdrop", in: pasteboard))
    }

    @Test func writesFiles() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let urls = [URL(filePath: "/tmp/a.pdf"), URL(filePath: "/tmp/b.pdf")]

        PasteboardWriter.writeFiles(urls, to: pasteboard, sourceBundleID: "com.example.wdrop")

        let read = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        #expect((read as? [URL]) == urls)
        #expect(PasteboardWriter.isWritten(by: "com.example.wdrop", in: pasteboard))
    }
}
