import AppKit
import Core
import Darwin
import Foundation
import Testing

@testable import Capture

@MainActor
struct ClipboardSaveQueueTests {
    private static let mib = 1_048_576

    /// 使用真正的 64 MiB 默认预算；第 5 条落盘，后面的条目不能绕过它先保存。
    @Test func defaultBudgetAndDiskShareFIFO() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(blocked: true)
        let queue = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        for index in 0..<6 {
            await queue.append(Self.entry(index, bytes: 16 * Self.mib))
        }
        #expect(queue.metrics.memoryBytes == 64 * Self.mib)
        #expect(queue.metrics.diskBytes == 32 * Self.mib)
        #expect(queue.metrics.peakMemoryBytes == 64 * Self.mib)
        #expect(queue.metrics.peakIngressBytes == 16 * Self.mib)
        #expect(queue.metrics.peakRetainedPayloadBytes == 80 * Self.mib)
        try assertPrivatePermissions(root)
        await writer.release()
        await queue.waitUntilSettled()
        #expect(await writer.saved == Array(0..<6).map(String.init))
        #expect(queue.metrics.pendingCount == 0)
        #expect(queue.metrics.memoryBytes == 0)
        #expect(queue.metrics.diskBytes == 0)
        #expect(queue.metrics.peakActiveReadBytes == 16 * Self.mib)
        #expect(await writer.spilledSaves == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    /// 用户可将单条上限设为 100 MiB；这条数据走磁盘，不谎称读取或处理峰值也只有 64 MiB。
    @Test func singleItemLargerThanBudgetUsesDisk() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(blocked: true)
        let queue = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        await queue.append(Self.entry(100, bytes: 100 * Self.mib))
        await writer.waitUntilStarted()
        #expect(queue.metrics.memoryBytes == 0)
        #expect(queue.metrics.diskBytes == 100 * Self.mib)
        #expect(queue.metrics.peakIngressBytes == 100 * Self.mib)
        #expect(queue.metrics.activeReadBytes == 100 * Self.mib)
        #expect(queue.metrics.peakRetainedPayloadBytes == 100 * Self.mib)
        await writer.release()
        await queue.waitUntilSettled()
        #expect(await writer.saved == ["100"])
        #expect(queue.metrics.pendingCount == 0)
    }

    @Test func failedSpillRetainsCapturedItemUntilRetry() async throws {
        let root = temporaryDirectory()
        try Data([0]).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(blocked: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 32, policy: ClipboardPolicy(), save: writer.save)
        // 先验证恢复失败不会忽略错误并开始接收新内容。
        await queue.recover()
        #expect(queue.hasFailure)
        try FileManager.default.removeItem(at: root)
        await queue.retry()
        #expect(!queue.hasFailure)
        await queue.append(Self.entry(0, bytes: 32))
        await writer.waitUntilStarted()
        try Data([0]).write(to: root)
        await queue.append(Self.entry(1, bytes: 32))
        #expect(queue.hasFailure)
        #expect(queue.metrics.pendingCount == 2)
        // 磁盘失败时宁可保留这一条已读取内容，也不偷偷丢弃；新捕获由 recorder 停止。
        #expect(queue.metrics.memoryBytes == 64)
        await writer.release()
        await queue.waitUntilSettled()
        #expect(await writer.saved == ["0"])
        #expect(queue.metrics.pendingCount == 1)
        try FileManager.default.removeItem(at: root)
        await queue.retry()
        await queue.waitUntilSettled()
        #expect(await writer.saved == ["0", "1"])
        #expect(!queue.hasFailure)
    }

    /// 失败保留的超大条目没有重新落盘前，反复点重试也不能放开新捕获、继续累加内存。
    @Test func retryKeepsCapturePausedUntilOversizedFailureFitsTheBudget() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(blocked: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 32, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        await queue.append(Self.entry(0, bytes: 16))
        await writer.waitUntilStarted()
        await queue.append(Self.entry(1, bytes: 16))
        #expect(queue.metrics.memoryBytes == 32)
        try Data([0]).write(to: root)
        await queue.append(Self.entry(2, bytes: 100))
        #expect(queue.hasFailure)
        #expect(queue.metrics.memoryBytes == 132)
        await writer.release()
        await queue.waitUntilSettled()
        #expect(queue.metrics.memoryBytes == 116)

        for _ in 0..<4 {
            await queue.retry()
            await queue.waitUntilSettled()
            #expect(queue.hasFailure)
            #expect(queue.metrics.memoryBytes == 116)
            #expect(queue.metrics.pendingCount == 2)
            #expect(await writer.saved == ["0"])
        }

        try FileManager.default.removeItem(at: root)
        await queue.retry()
        #expect(!queue.hasFailure)
        #expect(queue.metrics.memoryBytes <= 32)
        await queue.waitUntilSettled()
        #expect(await writer.saved == ["0", "1", "2"])
        #expect(queue.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func restartRecoversDiskAndPreservesCaptureTime() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let failedWriter = QueueTestWriter(fails: true)
        let captureTime = Date.now.addingTimeInterval(-300)
        var first: ClipboardSaveQueue? = ClipboardSaveQueue(
            directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: failedWriter.save)
        await first?.recover()
        await first?.append(Self.entry(42, bytes: 1_024, at: captureTime))
        await first?.waitUntilSettled()
        #expect(first?.hasFailure == true)
        #expect(first?.metrics.diskBytes == 1_024)
        first = nil

        let writer = QueueTestWriter()
        let restored = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(await writer.saved == ["42"])
        #expect(await writer.dates == [captureTime])
        #expect(restored.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func currentPolicyExpiresSensitiveSpoolBeforeRecovery() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let failedWriter = QueueTestWriter(fails: true)
        var oldPolicy = ClipboardPolicy()
        oldPolicy.sensitiveRetention = nil
        let first = ClipboardSaveQueue(directory: root, memoryBudget: 0, policy: oldPolicy, save: failedWriter.save)
        await first.recover()
        await first.append(Self.entry(1, bytes: 128, at: .now.addingTimeInterval(-7_200), sensitive: true))
        await first.waitUntilSettled()
        #expect(first.metrics.diskBytes == 128)
        var policy = ClipboardPolicy()
        policy.sensitiveRetention = 3_600
        let writer = QueueTestWriter()
        let restored = ClipboardSaveQueue(directory: root, policy: policy, save: writer.save)
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(await writer.saved.isEmpty)
        #expect(restored.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func pruningStillDeletesExpiredSensitiveContentWhenSaveIsBlocked() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(fails: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        let capturedAt = Date.now
        await queue.append(Self.entry(1, bytes: 128, at: capturedAt, sensitive: true))
        await queue.waitUntilSettled()
        #expect(queue.hasFailure)
        try await queue.prune(policy: ClipboardPolicy(), now: capturedAt.addingTimeInterval(25 * 3_600))
        #expect(queue.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func clearWaitsForCurrentSaveAndRemovesSpoolBeforeDatabase() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(blocked: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 128, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        await queue.append(Self.entry(0, bytes: 128))
        await writer.waitUntilStarted()
        await queue.append(Self.entry(1, bytes: 128))
        let clearing = Task {
            try await queue.clear(since: nil) { await writer.clear() }
        }
        // 确认 clear 已经进入维护屏障；当前保存被 gate 挡住，不靠任意 sleep 猜执行顺序。
        await Task.yield()
        await writer.release()
        try await clearing.value
        await queue.waitUntilSettled()
        #expect(await writer.saved.isEmpty)
        #expect(queue.metrics.pendingCount == 0)
        let restored = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(await writer.saved.isEmpty)
    }

    @Test func clearSinceOnlyRemovesMatchingCaptureTimes() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(fails: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        let now = Date.now
        await queue.append(Self.entry(0, bytes: 128, at: now.addingTimeInterval(-7_200)))
        await queue.waitUntilSettled()
        await queue.append(Self.entry(1, bytes: 128, at: now))
        try await queue.clear(since: now.addingTimeInterval(-3_600)) {}
        #expect(queue.metrics.pendingCount == 1)
        let successfulWriter = QueueTestWriter()
        let restored = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: successfulWriter.save)
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(await successfulWriter.saved == ["0"])
    }

    @Test func corruptRecoveryCannotMakeClearReportFalseSuccess() async throws {
        let root = temporaryDirectory()
        let corrupt = root.appending(path: "broken.pending", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("invalid manifest".utf8).write(to: corrupt.appending(path: "manifest.json"))
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter()
        let queue = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        #expect(queue.hasFailure)
        await #expect(throws: (any Error).self) {
            try await queue.clear(since: .now.addingTimeInterval(-3_600)) { await writer.clear() }
        }
        #expect(FileManager.default.fileExists(atPath: corrupt.path))
        try await queue.clear(since: nil) { await writer.clear() }
        #expect(!FileManager.default.fileExists(atPath: corrupt.path))
        await queue.retry()
        #expect(!queue.hasFailure)
        let restored = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(await writer.saved.isEmpty)
    }

    @Test func concurrentRecoveryAndClearNeverReplayClearedContent() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let failedWriter = QueueTestWriter(fails: true)
        let previous = ClipboardSaveQueue(
            directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: failedWriter.save)
        await previous.recover()
        for index in 0..<20 { await previous.append(Self.entry(index, bytes: 128)) }
        await previous.waitUntilSettled()

        let writer = QueueTestWriter()
        let queue = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        let recovery = Task { await queue.recover() }
        let clearing = Task { try await queue.clear(since: nil) { await writer.clear() } }
        await recovery.value
        try await clearing.value
        await queue.waitUntilSettled()
        #expect(await writer.saved.isEmpty)
        #expect(queue.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func overlappingPruneRetryAndClearSerializeTheirDiskChanges() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(fails: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        for index in 0..<20 { await queue.append(Self.entry(index, bytes: 128, sensitive: true)) }
        await queue.waitUntilSettled()
        let prune = Task { try await queue.prune(policy: ClipboardPolicy(), now: .now.addingTimeInterval(25 * 3_600)) }
        let retry = Task { await queue.retry() }
        let clear = Task { try await queue.clear(since: nil) {} }
        try await prune.value
        await retry.value
        try await clear.value
        #expect(!queue.hasFailure)
        #expect(queue.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    /// worker 完成队首时，后续 entry 正在写盘也不能提前消费它，否则会留下无主的恢复文件。
    @Test func finishingSaveDuringSpillLeavesNoOrphanFiles() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = QueueTestWriter(blocked: true)
        let queue = ClipboardSaveQueue(directory: root, memoryBudget: 128, policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        await queue.append(Self.entry(0, bytes: 128))
        await writer.waitUntilStarted()
        let append = Task { await queue.append(Self.entry(1, bytes: 16 * Self.mib)) }
        // append 已排在主 actor 上；release 与后台文件写入并发。
        await Task.yield()
        await writer.release()
        await append.value
        await queue.waitUntilSettled()
        #expect(await writer.saved == ["0", "1"])
        #expect(queue.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let restored = ClipboardSaveQueue(directory: root, policy: ClipboardPolicy(), save: writer.save)
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(await writer.saved == ["0", "1"])
    }

    @Test func receiptCleanupFailureDoesNotRetryAnAlreadyDeletedSpool() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase.inMemory()
        let writer = QueueTestWriter(database: database)
        let queue = ClipboardSaveQueue(
            directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: writer.save,
            cleanupReceipt: { _ in throw CocoaError(.fileWriteNoPermission) },
            reconcileReceipts: { try await writer.reconcileReceipts($0) })
        await queue.recover()
        let entry = Self.entry(42, bytes: 128)
        await queue.append(entry)
        await queue.waitUntilSettled()
        #expect(!queue.hasFailure)
        #expect(queue.metrics.pendingCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(try database.items(in: .clipboard).count == 1)

        // 文件已不存在，下次恢复对账应清理遗留 receipt；不重新读取已删除的临时文件。
        try database.clearClipboardHistory(since: nil)
        let restored = ClipboardSaveQueue(
            directory: root, policy: ClipboardPolicy(), save: writer.save,
            cleanupReceipt: { try await writer.cleanupReceipt($0) },
            reconcileReceipts: { try await writer.reconcileReceipts($0) })
        await restored.recover()
        await restored.waitUntilSettled()
        #expect(try database.items(in: .clipboard).isEmpty)
        try database.savePendingClipboardItem(entry.item, representations: entry.representations)
        #expect(try database.items(in: .clipboard).count == 1, "孤儿 receipt 已在完整恢复对账后清除")
    }

    /// CB-17：队首出队但尚未触发数组压缩前，必须立即清空已出队槽位对 `ClipboardEntry` 的强引用，避免内存超预算。
    @Test func dequeuedSlotsReleasePayloadsBeforeCompaction() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        final class StepGate: @unchecked Sendable {
            private let lock = NSLock()
            private var saveCount = 0
            private var secondStarted: CheckedContinuation<Void, Never>?
            private var secondGate: CheckedContinuation<Void, Never>?
            private var didStartSecond = false
            private var released = false

            func save(_ entry: ClipboardEntry, _ wasSpilled: Bool) async throws {
                let count: Int = lock.withLock {
                    saveCount += 1
                    return saveCount
                }
                guard count == 2 else { return }
                lock.withLock {
                    didStartSecond = true
                    secondStarted?.resume()
                    secondStarted = nil
                }
                let shouldWait: Bool = lock.withLock { !released }
                if shouldWait {
                    await withCheckedContinuation { continuation in
                        lock.withLock {
                            if released {
                                continuation.resume()
                            } else {
                                secondGate = continuation
                            }
                        }
                    }
                }
            }

            func waitForSecondSave() async {
                let already: Bool = lock.withLock { didStartSecond }
                if already { return }
                await withCheckedContinuation { continuation in
                    lock.withLock {
                        if didStartSecond {
                            continuation.resume()
                        } else {
                            secondStarted = continuation
                        }
                    }
                }
            }

            func releaseSecondSave() {
                lock.withLock {
                    released = true
                    secondGate?.resume()
                    secondGate = nil
                }
            }
        }

        let gate = StepGate()
        let queue = ClipboardSaveQueue(
            directory: root, memoryBudget: 64 * Self.mib, policy: ClipboardPolicy(),
            save: { entry, wasSpilled in try await gate.save(entry, wasSpilled) })
        await queue.recover()
        // 第 1 条立即完成并逻辑出队（pendingHead = 1，远低于 64 压缩阈值），第 2 条卡住以便观察。
        await queue.append(Self.entry(0, bytes: 10 * Self.mib))
        await queue.append(Self.entry(1, bytes: 10 * Self.mib))
        await queue.append(Self.entry(2, bytes: 10 * Self.mib))
        await gate.waitForSecondSave()

        // 第 1 条已出队，内存中仅应保留剩余 2 条未出队的槽位。
        #expect(queue.metrics.pendingCount == 2)
        #expect(queue.retainedEntryCountForTesting == 2)

        gate.releaseSecondSave()
        await queue.waitUntilSettled()
        #expect(queue.metrics.pendingCount == 0)
        #expect(queue.retainedEntryCountForTesting == 0)
    }

    /// 恢复期间的首次 trim 可能早于最后一条保存；队列排空后必须再执行保留条数和总大小规则。
    @Test func recorderTrimsFinalRecoveredBatch() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let failedWriter = QueueTestWriter(fails: true)
        let oldQueue = ClipboardSaveQueue(
            directory: root, memoryBudget: 0, policy: ClipboardPolicy(), save: failedWriter.save)
        await oldQueue.recover()
        for index in 0..<8 { await oldQueue.append(Self.entry(index, bytes: 128)) }
        await oldQueue.waitUntilSettled()
        #expect(oldQueue.metrics.pendingCount == 8)

        let database = try AppDatabase.inMemory()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var policy = ClipboardPolicy()
        policy.maximumItemCount = 3
        policy.maximumTotalSize = 240
        let recorder = ClipboardRecorder(
            database: database, pasteboard: pasteboard, ownBundleID: "com.example.test",
            policy: policy, pendingDirectory: root)
        recorder.start()
        defer { recorder.stop() }
        for _ in 0..<150 {
            if try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty,
                try database.items(in: .clipboard).count == 2
            {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(try database.items(in: .clipboard).map(\.title) == ["7", "6"])
        #expect(try database.clipboardHistorySize() <= 240)
    }

    /// 手动压力入口：使用独立 SQLite 和临时目录，阻塞 320 MiB 的不同记录后释放，连续三轮。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WDROP_MEMORY_STRESS"] == "1"))
    func defaultBudgetStress() async throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase.open(at: root.appending(path: "queue-test.sqlite"))
        let clock = ContinuousClock()
        let footprintBefore = Self.physicalFootprint()
        for round in 0..<3 {
            let writer = QueueTestWriter(blocked: true, database: database)
            let queue = ClipboardSaveQueue(
                directory: root.appending(path: "pending"), policy: ClipboardPolicy(), save: writer.save,
                cleanupReceipt: { try await writer.cleanupReceipt($0) },
                reconcileReceipts: { try await writer.reconcileReceipts($0) })
            await queue.recover()
            let start = clock.now
            for index in 0..<20 {
                await queue.append(Self.entry(round * 20 + index, bytes: 16 * Self.mib))
            }
            let enqueued = clock.now
            let blockedFootprint = Self.physicalFootprint()
            #expect(queue.metrics.memoryBytes == 64 * Self.mib)
            #expect(queue.metrics.diskBytes == 256 * Self.mib)
            await writer.release()
            await queue.waitUntilSettled()
            let end = clock.now
            #expect(await writer.saved == Array(round * 20..<round * 20 + 20).map(String.init))
            #expect(try database.items(in: .clipboard).count == (round + 1) * 20)
            #expect(queue.metrics.pendingCount == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "pending").path).isEmpty)
            let report: [String: Any] = [
                "round": round + 1, "items": 20, "payloadMiB": 320,
                "peakQueuedMiB": Double(queue.metrics.peakMemoryBytes) / Double(Self.mib),
                "peakIngressMiB": Double(queue.metrics.peakIngressBytes) / Double(Self.mib),
                "peakReadMiB": Double(queue.metrics.peakActiveReadBytes) / Double(Self.mib),
                "peakRetainedPayloadMiB": Double(queue.metrics.peakRetainedPayloadBytes) / Double(Self.mib),
                "peakDiskMiB": Double(queue.metrics.peakDiskBytes) / Double(Self.mib),
                "spilled": queue.metrics.spilledCount,
                "enqueueSeconds": Self.seconds(start.duration(to: enqueued)),
                "drainSeconds": Self.seconds(enqueued.duration(to: end)),
                "footprintBeforeMiB": Double(footprintBefore) / Double(Self.mib),
                "footprintBlockedMiB": Double(blockedFootprint) / Double(Self.mib),
                "footprintAfterMiB": Double(Self.physicalFootprint()) / Double(Self.mib),
            ]
            print("CAPTURE_MEMORY_STRESS " + Self.json(report))
        }
        let writer = QueueTestWriter(database: database)
        let queue = ClipboardSaveQueue(
            directory: root.appending(path: "pending"), policy: ClipboardPolicy(), save: writer.save)
        await queue.recover()
        var latencies: [Double] = []
        for index in 0..<100 {
            let start = clock.now
            await queue.append(Self.entry(1_000 + index, bytes: 4_096))
            await queue.waitUntilSettled()
            latencies.append(Self.seconds(start.duration(to: clock.now)) * 1_000)
        }
        latencies.sort()
        print(
            "CAPTURE_NORMAL_SAVE "
                + Self.json([
                    "items": 100, "payloadBytes": 4_096,
                    "medianMilliseconds": latencies[50], "p95Milliseconds": latencies[95],
                    "maxMilliseconds": latencies[99],
                ]))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "wdrop-queue-test-\(UUID())", directoryHint: .isDirectory)
    }

    private static func entry(_ index: Int, bytes: Int, at date: Date = .now, sensitive: Bool = false) -> ClipboardEntry
    {
        var item = Item(zone: .clipboard, storage: .copy, kind: .image, title: String(index), createdAt: date)
        item.contentHash = "queue-test-\(index)"
        item.isSensitive = sensitive
        let type = "public.data"
        let overhead = item.title.utf8.count + type.utf8.count
        precondition(bytes >= overhead)
        return ClipboardEntry(
            item: item,
            representations: [
                .init(itemIndex: 0, type: type, data: Data(repeating: UInt8(index % 251), count: bytes - overhead))
            ],
            files: [])
    }

    private func assertPrivatePermissions(_ directory: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        for subdirectory in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        {
            for file in try FileManager.default.contentsOfDirectory(at: subdirectory, includingPropertiesForKeys: nil) {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            }
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func json(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
    }
}

private actor QueueTestWriter {
    private var blocked: Bool
    private let fails: Bool
    private let database: AppDatabase?
    private var gate: [CheckedContinuation<Void, Never>] = []
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var started = false
    private(set) var saved: [String] = []
    private(set) var dates: [Date] = []
    private(set) var spilledSaves = 0

    init(blocked: Bool = false, fails: Bool = false, database: AppDatabase? = nil) {
        self.blocked = blocked
        self.fails = fails
        self.database = database
    }

    func save(_ entry: ClipboardEntry, _ wasSpilled: Bool) async throws {
        started = true
        for waiter in startedWaiters { waiter.resume() }
        startedWaiters.removeAll()
        if blocked { await withCheckedContinuation { gate.append($0) } }
        if fails { throw CocoaError(.fileWriteOutOfSpace) }
        if let number = Int(entry.item.title), let data = entry.representations.first?.data, !data.isEmpty {
            #expect(data.first == UInt8(number % 251))
            #expect(data.last == UInt8(number % 251))
        }
        // 在测试 actor 上同步写独立数据库，不占 MainActor。
        if wasSpilled {
            try database?.savePendingClipboardItem(
                entry.item, representations: entry.representations, files: entry.files)
            spilledSaves += 1
        } else {
            try database?.saveClipboardItem(entry.item, representations: entry.representations, files: entry.files)
        }
        saved.append(entry.item.title)
        dates.append(entry.item.createdAt)
    }

    func waitUntilStarted() async {
        if !started { await withCheckedContinuation { startedWaiters.append($0) } }
    }

    func release() {
        blocked = false
        for waiter in gate { waiter.resume() }
        gate.removeAll()
    }

    func clear() {
        saved.removeAll()
        dates.removeAll()
    }

    func cleanupReceipt(_ captureID: UUID) throws {
        try database?.removePendingClipboardReceipt(captureID: captureID)
    }

    func reconcileReceipts(_ captureIDs: Set<UUID>) throws {
        try database?.reconcilePendingClipboardReceipts(keeping: captureIDs)
    }
}
