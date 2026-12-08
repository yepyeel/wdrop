import Agent
import AgentProtocol
import Core
import Foundation
import GRDB
import Testing

@testable import Storage

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AgentWriteTests {
    @Test func sessionApprovalsKeepActivityWithoutCreatingClientRowsOrDuplicateSources() async throws {
        let fixture = try AgentServiceFixture()
        defer { fixture.remove() }
        let first = AgentPeer(
            key: "helper:111:1:0", executablePath: "/path/to/node",
            sessionApproval: AgentSessionApproval(interpreter: "node"))
        let second = AgentPeer(
            key: "helper:222:1:0", executablePath: "/path/to/node",
            sessionApproval: AgentSessionApproval(interpreter: "node"))
        let service = AgentAccessService(
            library: fixture.library, policy: { AgentAccessPolicy(isEnabled: true, mayWrite: true) },
            requestApproval: { record, decide in
                #expect(decide != nil)
                if record.clientKey == first.key { decide?(.allowed) }
            })
        let info = AgentClientInfo(name: "Script client", title: nil)
        let firstCall = AgentToolCall(tool: .addToShelf, arguments: ["text": "First session"], client: info)
        let secondCall = AgentToolCall(tool: .addToShelf, arguments: ["text": "Second session"], client: info)

        let a = try readSavedItem(await service.handle(first, firstCall), from: fixture)
        #expect(await service.handle(second, secondCall).error == .approvalRequired)
        second.sessionApproval?.decide(.allowed)
        let b = try readSavedItem(await service.handle(second, secondCall), from: fixture)
        #expect(a.sourceApp == Item.agentSourceIdentifier(for: "runtime:node"))
        #expect(a.sourceApp == b.sourceApp && a.sourceAppName == "node" && b.sourceAppName == "node")

        let (clients, activity) = try await fixture.database.writer.read { db in
            (try AgentClientRecord.fetchCount(db), try AgentActivityRecord.order(Column("rowID")).fetchAll(db))
        }
        #expect(clients == 0)
        #expect(activity.map(\.clientKey) == [first.key, second.key, second.key])
        #expect(activity.map(\.clientName) == ["Script client", "Script client", "Script client"])
        #expect(activity.map(\.outcome) == ["ok", "approval_required", "ok"])
    }

    @Test func textAndLinksKeepTheirSourceAndSensitiveTextStaysHidden() async throws {
        let fixture = try writingFixture()
        defer { fixture.remove() }
        let service = fixture.service()
        let text = await fixture.call(service, .addToShelf, ["text": "Synthetic note", "title": "Note from Agent"])
        let note = try readSavedItem(text, from: fixture)
        #expect(note.zone == .shelf && note.kind == .text)
        #expect(note.title == "Note from Agent")
        #expect(note.sourceAppName == "Fixture")
        let source = try #require(note.sourceApp)
        #expect(source.hasPrefix(Item.agentSourcePrefix) && !source.contains(fixture.peer.key))
        let matches = await fixture.call(service, .searchItems, ["source_app": .string(source)])
        #expect(matches.data["items"]?.array?.map { $0["id"]?.string.flatMap(UUID.init(uuidString:)) } == [note.id])
        let returned = await fixture.get(service, note)
        #expect(returned.data["text"] == "Synthetic note")

        let url = await fixture.call(service, .addToShelf, ["url": "https://example.invalid/stage6"])
        let link = try readSavedItem(url, from: fixture)
        #expect(link.kind == .link && link.linkFetchedAt != nil)
        #expect(link.sourceApp == source)
        #expect(try fixture.database.linksNeedingMetadata(since: .distantPast, limit: 20).isEmpty)

        let sensitive = await fixture.call(service, .addToShelf, ["text": "-----BEGIN PRIVATE KEY-----\nsynthetic"])
        #expect(sensitive.error == nil && sensitive.data["id"] == nil)
        let stored = try await fixture.database.writer.read { db in
            try Item.filter(Item.Columns.isSensitive).fetchOne(db)
        }
        let privateItem = try #require(stored)
        #expect(await fixture.get(service, privateItem).error == .notFound)
    }

    @Test func invalidAndProtectedInputsDoNotCreateItems() async throws {
        let fixture = try writingFixture()
        defer { fixture.remove() }
        let service = fixture.service()
        let outsideLink = fixture.folder.appending(path: "protected-link")
        try FileManager.default.createSymbolicLink(
            at: outsideLink, withDestinationURL: fixture.library.store.paths.database)
        let invalid: [[String: AgentJSON]] = [
            [:], ["text": "text", "url": "https://example.invalid"], ["text": "  "], ["url": "file:///tmp/file"],
            ["file_paths": []], ["file_paths": ["relative.txt"]], ["file_paths": ["/usr/bin/true"]],
            ["file_paths": ["/etc/hosts"]], ["file_paths": ["/private/etc/hosts"], "storage": "reference"],
            ["file_paths": [.string(outsideLink.path)]], ["text": "note", "storage": "moved"],
        ]
        for arguments in invalid {
            #expect(await fixture.call(service, .addToShelf, arguments).error == .invalidArgument)
        }
        let longText = String(repeating: "🙂", count: 262_145)
        #expect(await fixture.call(service, .addToShelf, ["text": .string(longText)]).error == .tooLarge)
        #expect(try await fixture.database.writer.read { try Item.fetchCount($0) } == 0)
    }

    @Test func copiedStackSurvivesRemovalOfOriginalsAndReferenceKeepsItsPath() async throws {
        let fixture = try writingFixture()
        defer { fixture.remove() }
        let service = fixture.service()
        let first = try file("first.txt", in: fixture)
        let second = try file("second.txt", in: fixture)
        let added = await fixture.call(
            service, .addToShelf,
            ["file_paths": [.string(first.path), .string(second.path)], "title": "Fixture stack"])
        let stack = try readSavedItem(added, from: fixture)
        #expect(stack.isStack && stack.storage == .copy && stack.title == "Fixture stack")
        let members = try await fixture.database.writer.read { db in
            try Item.filter(Item.Columns.parentRowID == stack.rowID).order(Item.Columns.rowID).fetchAll(db)
        }
        #expect(members.map(\.title) == ["first.txt", "second.txt"])
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
        for member in members {
            let result = await fixture.call(service, .exportItemFile, ["id": .string(member.id.uuidString)])
            let path = try #require(result.data["path"]?.string)
            #expect(try String(contentsOfFile: path, encoding: .utf8) == member.title)
        }

        let original = try file("reference.txt", in: fixture)
        let reference = await fixture.call(
            service, .addToShelf, ["file_paths": [.string(original.path)], "storage": "reference"])
        let item = try readSavedItem(reference, from: fixture)
        #expect(item.storage == .reference && item.blobHash == nil)
        #expect(fixture.library.currentURL(of: item)?.resolvingSymlinksInPath() == original.resolvingSymlinksInPath())
    }

    @Test func largeCrossVolumeCopyAndRunningOutOfSpaceLeaveOriginalsAndNoPartialStack() async throws {
        let fixture = try writingFixture { store in
            store.isOnLibraryVolume = { source, _ in
                if source.lastPathComponent == "no-space.txt" {
                    throw StorageError.notEnoughSpace(needed: 4_096, available: 0)
                }
                return source.lastPathComponent != "different-volume.txt"
            }
        }
        defer { fixture.remove() }
        let service = fixture.service()
        let differentVolume = try file("different-volume.txt", in: fixture)
        fixture.policy.largeFileThreshold = 0
        let large = await fixture.call(service, .addToShelf, ["file_paths": [.string(differentVolume.path)]])
        #expect(large.error == .needsUser)

        fixture.policy.largeFileThreshold = .max
        let first = try file("copied-before-error.txt", in: fixture)
        let second = try file("no-space.txt", in: fixture)
        let ranOut = await fixture.call(
            service, .addToShelf, ["file_paths": [.string(first.path), .string(second.path)]])
        #expect(ranOut.error == .needsUser)
        #expect(try await fixture.database.writer.read { try Item.fetchCount($0) } == 0)
        #expect(regularFiles(in: fixture.library.store.paths.blobs).isEmpty)
        for original in [differentVolume, first, second] {
            #expect(try String(contentsOf: original, encoding: .utf8) == original.lastPathComponent)
        }
    }

    @Test func revokedOrCancelledCopyRollsBackBeforeDatabaseCommit() async throws {
        for revoke in [true, false] {
            let (started, reportStart) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let fixture = try writingFixture { store in
                store.isOnLibraryVolume = { _, _ in
                    reportStart.yield(())
                    guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
                    return true
                }
            }
            defer { fixture.remove() }
            let service = fixture.service()
            let original = try file("concurrent.txt", in: fixture)
            let pending = Task {
                await fixture.call(service, .addToShelf, ["file_paths": [.string(original.path)]])
            }
            var notifications = started.makeAsyncIterator()
            _ = await notifications.next()
            if revoke {
                try fixture.database.setAgentDecision(.denied, for: fixture.peer.key)
            } else {
                pending.cancel()
            }
            release.signal()
            let result = await pending.value
            #expect(result.error == (revoke ? .accessDenied : .unavailable))
            #expect(try await fixture.database.writer.read { try Item.fetchCount($0) } == 0)
            #expect(regularFiles(in: fixture.library.store.paths.blobs).isEmpty)
            #expect(FileManager.default.fileExists(atPath: original.path))
        }
    }

    @Test func auditFailureRollsBackTheWriteAndKeepsSharedBlobs() async throws {
        let fixture = try writingFixture()
        defer { fixture.remove() }
        let service = fixture.service()
        let first = try file("shared.txt", in: fixture)
        let second = try file("new.txt", in: fixture)
        let existing = try fixture.library.addFiles([first], to: .shelf, as: .copy)
        let before = regularFiles(in: fixture.library.store.paths.blobs)
        #expect(before.count == 1)
        try await fixture.database.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fixture_audit_error BEFORE INSERT ON agentActivity
                    WHEN new.outcome = 'ok' BEGIN SELECT RAISE(ABORT, 'fixture'); END
                    """)
        }
        let failed = await fixture.call(
            service, .addToShelf, ["file_paths": [.string(first.path), .string(second.path)]])
        #expect(failed.error == .unavailable)
        #expect(try await fixture.database.writer.read { try Item.fetchCount($0) } == 1)
        #expect(try fixture.database.item(id: existing.id) != nil)
        #expect(regularFiles(in: fixture.library.store.paths.blobs) == before)
    }

    private func writingFixture(configure: (inout ContentStore) -> Void = { _ in }) throws -> AgentServiceFixture {
        let fixture = try AgentServiceFixture(configureStore: configure)
        fixture.policy.mayWrite = true
        try fixture.allow()
        return fixture
    }

    private func readSavedItem(_ result: AgentToolResult, from fixture: AgentServiceFixture) throws -> Item {
        #expect(result.error == nil)
        let id = try #require(result.data["id"]?.string.flatMap(UUID.init(uuidString:)))
        return try #require(try fixture.database.item(id: id))
    }

    private func file(_ name: String, in fixture: AgentServiceFixture) throws -> URL {
        let url = fixture.folder.appending(path: name)
        try Data(name.utf8).write(to: url)
        return url
    }

    private func regularFiles(in directory: URL) -> Set<URL> {
        let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return Set(
            entries?.compactMap { value in
                guard let url = value as? URL,
                    (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                else { return nil }
                return url
            } ?? [])
    }
}
