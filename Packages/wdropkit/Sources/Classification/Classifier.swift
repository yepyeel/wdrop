import Core
import Foundation
import Network
import OSLog

/// 自动分类的队列（PRD-03 §5）：静默运行，不弹窗、不发通知。
///
/// 等待分类的条目由数据库查询得出（`itemsNeedingClassification`），App 重启后自动继续。
/// 配置（服务、Key、模型等）变化时由 App 停掉这个队列，用新的配置再建一个。
public actor Classifier {
    /// JV-06 的状态。
    public enum Status: Sendable, Equatable {
        /// 正常：没有等待的条目，或正在分类。
        case normal
        case invalidKey
        case rateLimited
        case offline
        /// 服务器一直出错、连不上，或服务地址、模型名称不对：过一会儿再试，条目不标记为失败。
        case serviceError
    }

    /// 并发上限（PRD-03 §5.3）。
    static let concurrency = 4
    /// 429、5xx 时最多重试几次（PRD-03 §5.5）。
    static let maximumRetries = 5
    private let database: AppDatabase
    private let client: DecisionClient
    private let since: Date
    private let ignoredApps: Set<String>
    private let zones: Set<Zone>
    private let zoneSince: [Zone: Date]
    private var snapshots: [Item.ID: Item] = [:]
    private let pageCount: @Sendable (Item) -> Int?
    private let onStatus: @Sendable (Status) -> Void
    private let onSuccess: @Sendable (Decision) -> Void
    private let retryDelay: @Sendable (Int) -> Duration
    private let waitForNetwork: @Sendable () async -> Void
    private let queuePause: Duration
    private let logger = Logger(subsystem: AppIdentity.bundleID, category: "Classification")
    private var status: Status?
    /// PRD-03 §5.5：先保存已经收到的结果，数据库暂时写不进去时不能再次调用收费接口。
    private var pendingSaves: [Item.ID: PendingResult] = [:]

    private struct PendingResult {
        let category: String?
        let confidence: Double?
        let model: String?
        let suggestion: String?
    }

    /// - Parameters:
    ///   - since: 只给这个时间之后放进来的条目分类（打开智能分类的时间）。
    ///   - zoneSince: 各区域最近一次开启分类范围的时间（JV-09），之前放进来的条目同样只经补分类发送。
    ///   - ignoredApps: 剪贴板设置中忽略的 App（CB-11）：来自它们的条目永远不发送（PRD-03 §8）。
    ///   - pageCount: PDF 的页数（PRD-03 §5.2 的 `page_count`），由 App 读取文件得到。
    ///   - onSuccess: 每次请求成功后调用：JV-04「首次请求成功」也算 Key 通过测试。用量（JV-11）由队列自己记下。
    public init(
        database: AppDatabase, client: DecisionClient, since: Date, ignoredApps: Set<String> = [],
        zones: Set<Zone> = Set(Zone.allCases), zoneSince: [Zone: Date] = [:],
        pageCount: @escaping @Sendable (Item) -> Int? = { _ in nil },
        onStatus: @escaping @Sendable (Status) -> Void = { _ in },
        onSuccess: @escaping @Sendable (Decision) -> Void = { _ in },
        retryDelay: @escaping @Sendable (Int) -> Duration = { .seconds(1 << $0) },
        waitForNetwork: @escaping @Sendable () async -> Void = NetworkMonitor.waitForConnection,
        queuePause: Duration = .seconds(300)
    ) {
        self.database = database
        self.client = client
        self.since = since
        self.ignoredApps = ignoredApps
        self.zones = zones
        self.zoneSince = zoneSince
        self.pageCount = pageCount
        self.onStatus = onStatus
        self.onSuccess = onSuccess
        self.retryDelay = retryDelay
        self.waitForNetwork = waitForNetwork
        self.queuePause = queuePause
    }

    /// 一直运行到任务取消，或 API Key 无效。每当有新的条目等待分类，就处理完。
    public func run() async {
        do {
            for try await _ in database.observeClassificationBacklog(
                since: since, ignoredApps: ignoredApps, zones: zones, zoneSince: zoneSince)
            {
                guard !Task.isCancelled else { return }
                guard await drain() else { return }
            }
        } catch {
            logger.error("observe classification backlog failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 处理完所有等待的条目。API Key 无效时返回 false，队列停下，等用户改了配置再开始。
    func drain() async -> Bool {
        var offlineAttempts = 0
        while !Task.isCancelled {
            discardInvalidPendingSaves()
            guard
                let batch = try? database.itemsNeedingClassification(
                    since: since, ignoredApps: ignoredApps, zones: zones, zoneSince: zoneSince, limit: Self.concurrency),
                !batch.isEmpty
            else {
                report(.normal)
                return true
            }
            var outcomes = await withTaskGroup(of: Outcome.self) { group in
                for item in batch {
                    group.addTask { await self.classify(item) }
                }
                var outcomes: [Outcome] = []
                for await outcome in group {
                    outcomes.append(outcome)
                }
                return outcomes
            }
            // 配置变化时 App 会停掉这个队列：被取消的请求不说明服务出了问题，不再报告状态
            guard !Task.isCancelled else { return true }
            outcomes = await resolveFailures(in: outcomes)
            snapshots = snapshots.filter { pendingSaves[$0.key] != nil }
            if outcomes.contains(.invalidKey) {
                report(.invalidKey)
                return false
            }
            if outcomes.contains(.offline) {
                // PRD-03 §5.5：暂停队列，网络恢复后继续
                report(.offline)
                await waitForNetwork()
                // 网络监测可能显示已连接，但请求仍报告断网；也必须有重试间隔。
                if offlineAttempts < Self.maximumRetries {
                    try? await Task.sleep(for: retryDelay(offlineAttempts))
                    offlineAttempts += 1
                } else {
                    try? await Task.sleep(for: queuePause)
                    offlineAttempts = 0
                }
            } else if let halt = outcomes.first(where: {
                $0 == .rateLimited || $0 == .serviceError || $0 == .storageError
            }) {
                report(halt == .rateLimited ? .rateLimited : .serviceError)
                offlineAttempts = 0
                try? await Task.sleep(for: queuePause)
            } else {
                offlineAttempts = 0
                report(.normal)
            }
        }
        return true
    }

    /// JV-20、PRD-03 §5.5：保存失败期间，条目可能被删除、手动分类或撤回请求，之后不会再进入批次。
    /// 空队列也要释放这些旧结果和全文；读库失败不能当成失效，仍保留结果，避免恢复后再次计费。
    private func discardInvalidPendingSaves() {
        for id in pendingSaves.keys {
            do {
                if let snapshot = snapshots[id],
                    try database.classificationItem(
                        matching: snapshot, since: since, zones: zones, zoneSince: zoneSince,
                        ignoredApps: ignoredApps) != nil
                {
                    continue
                }
                pendingSaves[id] = nil
                snapshots[id] = nil
            } catch {
                logger.error("check pending classification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private enum Outcome: Equatable {
        /// 结果已经保存（包括复用已有的分类、标记为分类失败）。
        case done
        /// 请求成功，结果已经保存：说明服务正常。
        case answered
        case invalidKey, offline, rateLimited, serviceError, storageError
        /// 重试后仍然失败（服务器出错，或服务地址、模型名称看起来不对）。可能是服务的问题，
        /// 也可能只是这个条目的问题，由 `resolveFailures` 判断。
        case failed(Item.ID)
    }

    /// PRD-03 §5.5、D-34：重试后仍然失败的条目，先确认服务本身是否正常：同一批中有请求成功，
    /// 或者一个不含条目内容的测试请求成功，就只是这些条目的问题，标记为分类失败，不再重试，也不让整个队列停下；
    /// 否则按服务出错暂停，条目留在队列中，服务恢复后再分类。
    private func resolveFailures(in outcomes: [Outcome]) async -> [Outcome] {
        let failed = outcomes.compactMap { outcome -> Item.ID? in
            if case .failed(let id) = outcome { id } else { nil }
        }
        guard !failed.isEmpty else { return outcomes }
        let others = outcomes.filter { outcome in
            if case .failed = outcome { false } else { true }
        }
        // 同一批中已经有断网、限流等整体的问题：按那个问题暂停，失败的条目留在队列中
        guard others.allSatisfy({ $0 == .done || $0 == .answered }) else { return others }
        let service = others.contains(.answered) ? .answered : await checkService()
        guard service == .answered else { return others + [service] }
        logger.error("classification failed for \(failed.count, privacy: .public) item(s) while the service works")
        return others + failed.map { save($0, category: nil, confidence: nil, model: nil) }
    }

    /// 用测试连接的最小请求确认服务正常，不发送任何条目的内容（JV-03）。
    private func checkService() async -> Outcome {
        do {
            let decision = try await client.testConnection()
            recordUsage(of: decision)
            onSuccess(decision)
            return .answered
        } catch ClassificationError.invalidKey {
            return .invalidKey
        } catch ClassificationError.offline {
            return .offline
        } catch ClassificationError.rateLimited {
            return .rateLimited
        } catch {
            return .serviceError
        }
    }

    private func classify(_ snapshot: Item) async -> Outcome {
        guard !Task.isCancelled,
            let item = try? database.classificationItem(
                matching: snapshot, since: since, zones: zones, zoneSince: zoneSince, ignoredApps: ignoredApps)
        else { return .done }
        if snapshots[item.id]?.classificationRequest != item.classificationRequest { pendingSaves[item.id] = nil }
        snapshots[item.id] = item
        if let pending = pendingSaves[item.id] { return persist(pending, for: item.id) }
        // PRD-03 §5.1：内容相同的条目已有自动分类时直接复用，不再请求
        if !item.classificationForcesRequest, let existing = try? database.existingClassification(for: item) {
            return save(
                item.id, category: existing.category, confidence: existing.categoryConfidence,
                model: existing.categoryModel)
        }
        var isShortened = false
        var attempt = 0
        while !Task.isCancelled {
            do {
                guard
                    let current = try database.classificationItem(
                        matching: item, since: since, zones: zones, zoneSince: zoneSince, ignoredApps: ignoredApps)
                else { return .done }
                var state = ClassificationState(
                    item: current, excerptLength: client.configuration.excerptLength, pageCount: pageCount(current))
                if isShortened { state = state.shortened() }
                let decision = try await client.decide(state)
                // JV-11：请求已经计费，队列被取消也要记下用量
                recordUsage(of: decision)
                guard !Task.isCancelled else { return .done }
                onSuccess(decision)
                let isConfident = decision.confidence >= client.configuration.threshold
                let outcome = save(
                    item.id, category: isConfident ? decision.choice : nil, confidence: decision.confidence,
                    model: decision.model, suggestion: isConfident ? nil : decision.choice)
                return outcome == .done ? .answered : outcome
            } catch let error as ClassificationError {
                switch error {
                case .invalidKey:
                    return .invalidKey
                case .offline:
                    return .offline
                case .rateLimited(let retryAfter):
                    guard attempt < Self.maximumRetries else { return .rateLimited }
                    try? await Task.sleep(for: retryAfter.map { .seconds($0) } ?? retryDelay(attempt))
                    attempt += 1
                case .server:
                    guard attempt < Self.maximumRetries else { return .failed(item.id) }
                    try? await Task.sleep(for: retryDelay(attempt))
                    attempt += 1
                case .connectionFailed(let code) where Self.retryableConnectionErrors.contains(code):
                    // PRD-03 §5.5：DNS/目标主机不可达不等于本机断网，按退避重试上限处理。
                    guard attempt < Self.maximumRetries else { return .serviceError }
                    try? await Task.sleep(for: retryDelay(attempt))
                    attempt += 1
                case .contextTooLong where !isShortened:
                    isShortened = true
                case .contextTooLong, .badRequest, .refused, .invalidResponse:
                    // PRD-03 §5.5：记录错误，这个条目标记为分类失败，不再重试
                    logger.error("classification failed for an item: \(String(describing: error), privacy: .public)")
                    return save(item.id, category: nil, confidence: nil, model: nil)
                case .misconfigured:
                    // 404 通常是服务地址或模型不对，但错误说明碰巧提到 model 的 4xx 也可能只是这个条目的问题
                    return .failed(item.id)
                case .connectionFailed:
                    return .serviceError
                }
            } catch {
                return .failed(item.id)
            }
        }
        return .done
    }

    private static let retryableConnectionErrors = Set([
        URLError.networkConnectionLost.rawValue, URLError.cannotFindHost.rawValue,
        URLError.cannotConnectToHost.rawValue, URLError.dnsLookupFailed.rawValue, URLError.timedOut.rawValue,
    ])

    private func save(
        _ id: Item.ID, category: String?, confidence: Double?, model: String?, suggestion: String? = nil
    ) -> Outcome {
        let result = PendingResult(category: category, confidence: confidence, model: model, suggestion: suggestion)
        pendingSaves[id] = result
        return persist(result, for: id)
    }

    private func persist(_ result: PendingResult, for id: Item.ID) -> Outcome {
        do {
            guard !Task.isCancelled, let snapshot = snapshots[id],
                (try database.classificationItem(
                    matching: snapshot, since: since, zones: zones, zoneSince: zoneSince, ignoredApps: ignoredApps))
                    != nil
            else {
                pendingSaves[id] = nil
                return .done
            }
            try database.saveClassification(
                category: result.category, confidence: result.confidence, model: result.model,
                suggestion: result.suggestion, for: id, request: snapshot.classificationRequest, zones: zones,
                ignoredApps: ignoredApps)
            pendingSaves[id] = nil
            return .done
        } catch {
            logger.error("save classification failed: \(error.localizedDescription, privacy: .public)")
            return .storageError
        }
    }

    /// JV-11：统计写不进去只影响用量显示，不影响分类结果。
    private func recordUsage(of decision: Decision) {
        do {
            try database.recordUsage(of: decision, provider: client.configuration.provider)
        } catch {
            logger.error("record classification usage failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func report(_ status: Status) {
        guard status != self.status else { return }
        self.status = status
        onStatus(status)
    }
}

/// 网络状态（PRD-03 §5.5：网络不可用时暂停队列）。
public enum NetworkMonitor {
    /// 等到有可用的网络连接。
    @Sendable public static func waitForConnection() async {
        let monitor = NWPathMonitor()
        let stream = AsyncStream<NWPath> { continuation in
            monitor.pathUpdateHandler = { continuation.yield($0) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "com.yepyeel.wdrop.network"))
        }
        for await path in stream where path.status == .satisfied {
            return
        }
    }
}
