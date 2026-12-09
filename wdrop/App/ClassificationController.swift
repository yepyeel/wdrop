import Capture
import Classification
import Core
import Foundation
import OSLog
import Observation
import PDFKit
import Storage

/// 智能分类（PRD-03 §4）：按设置启动和停止分类队列，显示状态（JV-06）。
///
/// 只有打开了开关、并且保存了 API Key 时才运行；其他时候不发起任何与分类有关的网络请求（PRD-03 §8、D-13）。
@Observable
final class ClassificationController {
    /// JV-06 的状态。
    enum Status: Equatable {
        case off, notConfigured, normal, invalidKey, rateLimited, offline, serviceError
    }

    private(set) var status: Status = .off
    @ObservationIgnored let keyStore = APIKeyStore()
    /// 内存缓存已成功读取的非空 Keychain 密钥，避免无关 UserDefaults 写入重复触发 Keychain IPC；
    /// 读取失败或为空时不缓存，确保开机钥匙串尚未解锁等临时状态可自愈。
    @ObservationIgnored private var cachedKeys: [DecisionProvider: String] = [:]
    @ObservationIgnored private let library: Library
    @ObservationIgnored private var running: Run?
    @ObservationIgnored private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "Classification")

    /// 正在运行的分类队列，以及启动它时的设置：设置变化后用新的设置重新开始。
    private struct Run {
        /// 区分新旧队列：只接受当前队列报告的状态。
        let id: UUID
        let configuration: ClassifierConfiguration
        let since: Date
        let ignoredApps: Set<String>
        let zones: Set<Zone>
        let zoneSince: [Zone: Date]
        let task: Task<Void, Never>
    }

    init(library: Library) {
        self.library = library
    }

    private var defaults: UserDefaults { .standard }

    var provider: DecisionProvider {
        DecisionProvider(rawValue: defaults.string(forKey: Preferences.Key.classificationProvider) ?? "") ?? .typeSafe
    }

    /// 保存或删除 API Key 后调用，刷新缓存的 Keychain 读取结果。
    func invalidateCachedKey(for provider: DecisionProvider? = nil) {
        if let provider {
            cachedKeys.removeValue(forKey: provider)
        } else {
            cachedKeys.removeAll()
        }
    }

    private func storedKey(for provider: DecisionProvider) -> String? {
        if let cached = cachedKeys[provider] {
            return cached
        }
        guard let fetched = keyStore.key(for: provider), !fetched.isEmpty else {
            return nil
        }
        cachedKeys[provider] = fetched
        return fetched
    }

    /// 设置中的配置；`apiKey` 为 nil 时用钥匙串中保存的。没有 API Key 时为 nil。
    func configuration(provider: DecisionProvider? = nil, apiKey: String? = nil) -> ClassifierConfiguration? {
        let provider = provider ?? self.provider
        guard let key = apiKey ?? storedKey(for: provider), !key.isEmpty else { return nil }
        let settings = ClassificationPreferences(defaults: defaults).settings(for: provider)
        let baseURL = settings.baseURL.isEmpty ? nil : URL(string: settings.baseURL)
        return ClassifierConfiguration(
            provider: provider, apiKey: key, model: settings.model,
            baseURL: baseURL, threshold: defaults.double(forKey: Preferences.Key.classificationThreshold),
            excerptLength: defaults.integer(forKey: Preferences.Key.classificationExcerptLength),
            categories: CategoryCatalog.stored(in: defaults).automatic)
    }

    /// 设置变化后调用。配置没有变化时保持运行，不重复开始。
    func apply() {
        guard defaults.bool(forKey: Preferences.Key.classificationEnabled) else {
            // JV-08：关闭后立即停止新请求，已有的分类保留
            stop(.off)
            return
        }
        guard let configuration = configuration() else {
            stop(.notConfigured)
            return
        }
        // JV-04：服务已经拒绝了这个 API Key，不再用它发送条目的内容，等用户改配置或测试连接通过
        guard !defaults.bool(forKey: Preferences.Key.classificationKeyRejected) else {
            stop(.invalidKey)
            return
        }
        let since = Date(timeIntervalSince1970: defaults.double(forKey: Preferences.Key.classificationEnabledSince))
        // PRD-03 §8：被忽略 App 中的条目永远不发送，忽略列表变化后也要立即生效
        let ignoredApps = ClipboardPolicy(userDefaults: defaults).ignoredApps
        let preferences = ClassificationPreferences(defaults: defaults)
        let zones = preferences.zones
        let zoneSince = preferences.zoneSince
        if let running, running.configuration == configuration, running.since == since,
            running.ignoredApps == ignoredApps, running.zones == zones, running.zoneSince == zoneSince
        {
            return
        }
        stop(.normal)
        let library = library
        let id = UUID()
        let classifier = Classifier(
            database: library.database, client: DecisionClient(configuration: configuration), since: since,
            ignoredApps: ignoredApps, zones: zones, zoneSince: zoneSince,
            pageCount: { Self.pageCount(of: $0, in: library) },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.update(status, from: id) }
            },
            onSuccess: { [weak self] _ in
                Task { @MainActor in self?.didSucceed(from: id) }
            })
        running = Run(
            id: id, configuration: configuration, since: since, ignoredApps: ignoredApps, zones: zones,
            zoneSince: zoneSince, task: Task { await classifier.run() })
    }

    private func stop(_ status: Status) {
        running?.task.cancel()
        running = nil
        self.status = status
    }

    /// JV-06：配置变化后旧队列已经停下，它晚到的状态不能覆盖新队列的状态。
    private func update(_ status: Classifier.Status, from id: UUID) {
        guard running?.id == id else { return }
        switch status {
        case .normal: self.status = .normal
        case .invalidKey:
            self.status = .invalidKey
            defaults.set(false, forKey: Preferences.Key.classificationKeyVerified)
            defaults.set(true, forKey: Preferences.Key.classificationKeyRejected)
        case .rateLimited: self.status = .rateLimited
        case .offline: self.status = .offline
        case .serviceError: self.status = .serviceError
        }
    }

    /// JV-04：首次请求成功也算 API Key 通过了测试。旧队列晚到的结果不算，它用的可能是另一个 Key。
    private func didSucceed(from id: UUID) {
        guard running?.id == id, !defaults.bool(forKey: Preferences.Key.classificationKeyVerified) else { return }
        defaults.set(true, forKey: Preferences.Key.classificationKeyVerified)
    }

    /// JV-03：用设置中的配置发送一个最小请求。成功时记下 API Key 已通过测试，必要时重新开始分类。
    func testConnection(_ configuration: ClassifierConfiguration) async -> Result<Decision, ClassificationError> {
        do {
            let decision = try await DecisionClient(configuration: configuration).testConnection()
            // JV-11：测试连接同样计费
            do {
                try library.database.recordUsage(of: decision, provider: configuration.provider)
            } catch {
                logger.error("record classification usage failed: \(error.localizedDescription, privacy: .public)")
            }
            defaults.set(true, forKey: Preferences.Key.classificationKeyVerified)
            defaults.set(false, forKey: Preferences.Key.classificationKeyRejected)
            if status == .invalidKey || status == .serviceError {
                // API Key 无效、服务出错时队列已经停下，测试通过后重新开始
                running?.task.cancel()
                running = nil
                apply()
            }
            return .success(decision)
        } catch let error as ClassificationError {
            return .failure(error)
        } catch {
            return .failure(.invalidResponse)
        }
    }

    /// JV-01：服务提供的模型。
    func models(_ configuration: ClassifierConfiguration) async throws -> [String] {
        try await DecisionClient(configuration: configuration).models()
    }

    /// PRD-03 §5.2 的 `page_count`：只读 PDF 的页数。引用的文件还没有下载到本地时不读，引用不触发下载（PRD-02 §12）。
    nonisolated private static func pageCount(of item: Item, in library: Library) -> Int? {
        guard item.kind == .pdf, let url = library.currentURL(of: item),
            item.storage != .reference || !ContentStore.isDataless(url)
        else { return nil }
        return PDFDocument(url: url)?.pageCount
    }
}
