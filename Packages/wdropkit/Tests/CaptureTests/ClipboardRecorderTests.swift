import AppKit
import Core
import Testing

@testable import Capture

@MainActor
struct ClipboardRecorderTests {
    /// CB-12：暂停时取消了等待中的轮询，期间的内容不能入库，也不能在恢复时补录。
    @Test func pauseSkipsNewContentAndResumeOnlyRecordsLaterCopies() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let database = try AppDatabase.inMemory()
        var policy = ClipboardPolicy()
        policy.ignoredApps = []
        let recorder = ClipboardRecorder(
            database: database, pasteboard: pasteboard, ownBundleID: "com.example.test", policy: policy)
        recorder.start()
        defer { recorder.stop() }
        try await Task.sleep(for: .milliseconds(50))

        recorder.pause(for: nil)
        pasteboard.clearContents()
        pasteboard.setString("copied while paused", forType: .string)
        try await Task.sleep(for: .milliseconds(150))
        #expect(recorder.isPaused)
        #expect(try database.items(in: .clipboard).isEmpty)

        recorder.resume()
        // 即使测试机处于空闲状态，也等过一次 2 s 的轮询，确认不会补录暂停期间的内容。
        try await Task.sleep(for: .milliseconds(2_100))
        #expect(!recorder.isPaused)
        #expect(try database.items(in: .clipboard).isEmpty)

        pasteboard.clearContents()
        pasteboard.setString("copied after resume", forType: .string)
        for _ in 0..<150 {
            if try !database.items(in: .clipboard).isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try database.items(in: .clipboard).map(\.title) == ["copied after resume"])
    }

    /// PRD-04 §8：关闭「记录剪贴板」后不再记录，重新打开后记录之后的复制。
    @Test func disabledRecorderSkipsCopies() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let database = try AppDatabase.inMemory()
        var policy = ClipboardPolicy()
        policy.ignoredApps = []
        let recorder = ClipboardRecorder(
            database: database, pasteboard: pasteboard, ownBundleID: "com.example.test", policy: policy)
        recorder.isEnabled = false
        recorder.start()
        defer { recorder.stop() }

        pasteboard.clearContents()
        pasteboard.setString("copied while off", forType: .string)
        try await Task.sleep(for: .milliseconds(700))
        #expect(try database.items(in: .clipboard).isEmpty)

        recorder.isEnabled = true
        pasteboard.clearContents()
        pasteboard.setString("copied after turning on", forType: .string)
        for _ in 0..<150 {
            if try !database.items(in: .clipboard).isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try database.items(in: .clipboard).map(\.title) == ["copied after turning on"])
    }

    /// CB-17：失败暂停独立于用户暂停/记录开关，不能通过定时恢复或切换开关绕过。
    @Test func failedRecoveryKeepsCaptureStoppedUntilExplicitRetry() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let root = FileManager.default.temporaryDirectory.appending(path: "wdrop-recovery-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let broken = root.appending(path: "broken.pending")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: broken.appending(path: "manifest.json"))
        let database = try AppDatabase.inMemory()
        var policy = ClipboardPolicy()
        policy.ignoredApps = []
        let recorder = ClipboardRecorder(
            database: database, pasteboard: pasteboard, ownBundleID: "com.example.test",
            policy: policy, pendingDirectory: root)
        recorder.start()
        defer { recorder.stop() }
        for _ in 0..<100 {
            if recorder.hasPendingSaveFailure { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(recorder.hasPendingSaveFailure)
        recorder.pause(for: nil)
        recorder.resume()
        recorder.isEnabled = false
        recorder.isEnabled = true
        pasteboard.clearContents()
        pasteboard.setString("must not capture during storage failure", forType: .string)
        try await Task.sleep(for: .milliseconds(700))
        #expect(recorder.hasPendingSaveFailure)
        #expect(try database.items(in: .clipboard).isEmpty)

        try await recorder.clearHistory(since: nil)
        recorder.retryPendingSaves()
        for _ in 0..<100 {
            if !recorder.hasPendingSaveFailure { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!recorder.hasPendingSaveFailure)
        pasteboard.clearContents()
        pasteboard.setString("copied after recovery", forType: .string)
        for _ in 0..<150 {
            if try !database.items(in: .clipboard).isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try database.items(in: .clipboard).map(\.title) == ["copied after recovery"])
    }
}

/// PRD-04 §8：设置中的值换算成记录规则。
struct ClipboardPolicyTests {
    @Test func readsUserSettings() throws {
        let suite = "com.example.wdrop.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        Preferences.registerDefaults(in: defaults)

        #expect(ClipboardPolicy(userDefaults: defaults) == ClipboardPolicy())

        defaults.set(0, forKey: Preferences.Key.clipboardRetentionDays)
        defaults.set(500, forKey: Preferences.Key.clipboardMaximumItemCount)
        defaults.set(5, forKey: Preferences.Key.clipboardMaximumItemSizeMB)
        defaults.set(["com.example.secret"], forKey: Preferences.Key.clipboardIgnoredApps)
        defaults.set(true, forKey: Preferences.Key.clipboardRecordsAutoGenerated)
        let policy = ClipboardPolicy(userDefaults: defaults)

        #expect(policy.retention == nil)
        #expect(policy.maximumItemCount == 500)
        #expect(policy.maximumItemSize == 5 * 1_048_576)
        #expect(policy.ignoredApps == ["com.example.secret"])
        #expect(policy.recordsAutoGenerated)
    }
}
