import Capture
import Classification
import Core
import GRDB
import OSLog
import SwiftUI

/// 设置 → 智能分类（PRD-03 §4、§10）：开关、范围和已有条目。决策模型在「模型」页配置（D-86）。
struct ClassificationSettingsView: View {
    let controller: ClassificationController
    let database: AppDatabase
    var redirect: ManagementModel.SettingsRedirect? = nil
    var onReturnFromRedirect: () -> Void = {}
    var onDismissRedirect: () -> Void = {}
    let onOpenModels: () -> Void

    @AppStorage(Preferences.Key.classificationEnabled) private var isEnabled = false
    @AppStorage(Preferences.Key.classificationProvider) private var providerName = DecisionProvider.typeSafe.rawValue
    private let preferences = ClassificationPreferences()
    @AppStorage(Preferences.Key.classificationEnabledSince) private var enabledSince = 0.0
    @AppStorage(Preferences.Key.classificationHasShownDisclosure) private var hasShownDisclosure = false
    @AppStorage(Preferences.Key.classificationThreshold) private var threshold = 0.6
    @AppStorage(Preferences.Key.classificationExcerptLength) private var excerptLength = 4_000

    @AppStorage(Preferences.Key.classificationClipboard) private var includesClipboard = false
    @AppStorage(Preferences.Key.classificationShelf) private var includesShelf = true
    @AppStorage(Preferences.Key.classificationLibrary) private var includesLibrary = true
    @AppStorage(Preferences.Key.classificationHasOfferedBackfill) private var hasOfferedBackfill = false
    @State private var classificationPlan: ClassificationPlan?
    @State private var isConfirmingPlan = false
    @State private var isReclassifying = false
    @State private var isPreparingPlan = false
    @State private var planError = false
    @State private var queuedCount: Int?

    @State private var isConfigured = false
    @State private var isShowingDisclosure = false
    @State private var automaticCount = 0
    @State private var isConfirmingClear = false
    @State private var usage = ClassificationUsage()

    private var provider: DecisionProvider { DecisionProvider(rawValue: providerName) ?? .typeSafe }

    var body: some View {
        SettingsForm(.classification) {
            if let redirect {
                SettingsRedirectBanner(
                    redirect: redirect, onReturn: onReturnFromRedirect, onDismiss: onDismissRedirect)
            }
            SettingsSection {
                SettingsToggle("Categorize new items automatically", icon: "sparkles", isOn: enabledBinding)
                if isEnabled {
                    SettingsRow("Status", icon: "dot.radiowaves.left.and.right") {
                        // U-08：全设置统一复用 SettingsStatusBadge 胶囊状态样式。
                        SettingsStatusBadge(
                            title: controller.status.title, systemImage: controller.status.systemImage,
                            color: controller.status.color)
                    }
                }
                SettingsRow("Decision Model", icon: "cpu") {
                    HStack {
                        if isConfigured {
                            Text(verbatim: provider.name).foregroundStyle(.secondary)
                        } else {
                            Text("Not configured").foregroundStyle(.secondary)
                        }
                        Button("Configure", action: onOpenModels)
                    }
                }
            } footer: {
                Text(
                    "wdrop sends the name, type, size, source app and the beginning of the text of new items in the classification scope to the decision model to pick a category. Images and original files aren't sent."
                )
            }

            SettingsSection("Classification Scope") {
                SettingsToggle(
                    "Clipboard", icon: "doc.on.clipboard", isOn: scopeBinding(.clipboard, $includesClipboard))
                SettingsToggle("Shelf", icon: "tray", isOn: scopeBinding(.shelf, $includesShelf))
                SettingsToggle("Library", icon: "archivebox", isOn: scopeBinding(.library, $includesLibrary))
            } footer: {
                Text(
                    "Copied snippets often lack context, so Clipboard is off by default. Items you pin to the library follow the Library setting."
                )
            }

            SettingsSection {
                SettingsDisclosure("Advanced") {
                    SettingsPicker("Minimum Confidence", selection: $threshold) {
                        ForEach([0.5, 0.6, 0.7, 0.8], id: \.self) { value in
                            Text(value, format: .percent).tag(value)
                        }
                    }
                    SettingsPicker("Text Sent per Item", selection: $excerptLength) {
                        // 文件的正文摘录最多 4,000 个字（PRD-03 §5.2），更长的设置没有作用
                        ForEach([1_000, 2_000, 4_000], id: \.self) { length in
                            Text("Up to \(length) characters").tag(length)
                        }
                    }
                }
            }

            SettingsSection {
                SettingsRow("Existing Items", icon: "square.stack.3d.up") {
                    if isPreparingPlan { ProgressView().controlSize(.small) }
                    Button("Categorize") { preparePlan(reclassify: false) }
                        .help("Requests categories for items in the enabled areas that don't have one yet.")
                    Button("Recategorize") { preparePlan(reclassify: true) }
                        .help("Requests new categories for items in the enabled areas. Manual categories are kept.")
                }
                .disabled(!isEnabled || isPreparingPlan)
            } footer: {
                if let queuedCount {
                    Text("Queued \(queuedCount) items")
                } else if planError {
                    Text("Couldn't prepare classification. Try again.").foregroundStyle(.red)
                }
            }

            if provider.tracksUsage { usageSection }

            SettingsSection {
                SettingsRow("Automatic categories", icon: "tag.slash") {
                    Button("Clear All") {
                        automaticCount = (try? database.automaticCategoryCount()) ?? 0
                        isConfirmingClear = true
                    }
                }
            } footer: {
                Text("Categories you set yourself are kept. Cleared items aren't categorized again automatically.")
            }
        }
        .confirmationDialog(
            isReclassifying ? "Recategorize Items?" : "Categorize Existing Items?",
            isPresented: $isConfirmingPlan, titleVisibility: .visible
        ) {
            Button(isReclassifying ? "Recategorize" : "Categorize") {
                didAnswerPlan()
                enqueuePlan()
            }
            .disabled(classificationPlan?.count == 0 || !isEnabled)
            Button("Cancel", role: .cancel) { didAnswerPlan() }
        } message: {
            if let classificationPlan {
                Text(
                    "\(classificationPlan.count) items · approximately \(classificationPlan.estimatedTokens) input tokens. Only enabled areas are included; manual categories are kept. Actual usage may differ."
                )
            }
        }
        .onAppear { isConfigured = controller.configuration() != nil }
        .task(id: providerName) { await observeUsage() }
        // JV-05：第一次打开时说明会发送什么、发送给谁、可以随时关闭
        .alert("Turn On Smart Categories?", isPresented: $isShowingDisclosure) {
            Button("Turn On") {
                hasShownDisclosure = true
                setEnabled(true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "wdrop will send the name, type, size, source app and up to \(excerptLength) characters of text of new items in the classification scope to \(provider.name) over HTTPS to pick a category. By default, clipboard items are sent only after you pin them to the library. Images, original files and sensitive clipboard content are never sent. You can turn this off at any time."
            )
        }
        .confirmationDialog(
            "Clear \(automaticCount) automatic categories?", isPresented: $isConfirmingClear
        ) {
            Button("Clear", role: .destructive) {
                ClassificationPreferences.invalidateQueuedRequests()
                _ = try? database.clearAutomaticCategories()
            }
        }
    }

    // MARK: - 用量统计（JV-11、D-48）

    private static let costFormat = Decimal.FormatStyle.Currency(code: "USD").precision(.significantDigits(1...3))

    /// 只有 TypeSafe Jev 显示；OpenAI Decisions API 没有公开价格，不统计也不显示。
    @ViewBuilder private var usageSection: some View {
        SettingsSection("Usage This Month") {
            SettingsRow("Requests") { Text(usage.requests, format: .number).monospacedDigit() }
            SettingsRow("Input Tokens") { Text(usage.inputTokens, format: .number).monospacedDigit() }
            if let cost = provider.estimatedCost(of: usage) {
                SettingsRow("Estimated Cost") { Text(cost, format: Self.costFormat).monospacedDigit() }
            }
        } footer: {
            if let price = provider.inputPricePerMillionTokens {
                Text(
                    "Counted from the usage \(provider.name) reports, at \(price, format: Self.costFormat) per million input tokens. Your bill from the service is final."
                )
            }
            if usage.unreportedRequests > 0 {
                Text("\(usage.unreportedRequests) requests didn't report usage and aren't included.")
            }
        }
    }

    /// 每次请求成功后数据库变化，这里随之更新。切换服务时重新开始观察。
    private func observeUsage() async {
        usage = ClassificationUsage()
        guard provider.tracksUsage else { return }
        do {
            for try await usage in database.observeClassificationUsage(provider: provider.rawValue) {
                self.usage = usage
            }
        } catch is CancellationError {
        } catch {
            Logger(subsystem: AppInfo.bundleIdentifier, category: "Classification")
                .error("observe classification usage failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 开关和配置

    private var enabledBinding: Binding<Bool> {
        Binding {
            isEnabled
        } set: { isOn in
            if isOn, controller.configuration() == nil {
                // D-86：还没有配置决策模型时先去配置，开关不打开
                onOpenModels()
            } else if isOn, !hasShownDisclosure {
                isShowingDisclosure = true
            } else {
                setEnabled(isOn)
            }
        }
    }

    /// JV-10：首次开启时提供补分类，之后可从设置中主动发起。
    private func setEnabled(_ isOn: Bool) {
        if isOn { enabledSince = Date.now.timeIntervalSince1970 }
        isEnabled = isOn
        controller.apply()
        // JV-08：关闭时撤回还没处理的补分类和重新分类，再次开启后之前的条目要重新确认。
        // 在主线程同步完成，用户再次打开开关时不会读到旧的请求。
        if !isOn {
            ClassificationPreferences.invalidateQueuedRequests()
            _ = try? database.cancelClassificationRequests()
        }
        if isOn, !hasOfferedBackfill { preparePlan(reclassify: false, firstOffer: true) }
    }

    /// JV-09：重新开启的区域只自动分类之后放进来的条目，关闭期间的条目经补分类确认后发送；
    /// 关闭时撤回这个区域还没处理的补分类和重新分类。
    private func scopeBinding(_ zone: Zone, _ isIncluded: Binding<Bool>) -> Binding<Bool> {
        Binding {
            isIncluded.wrappedValue
        } set: { isOn in
            guard isOn != isIncluded.wrappedValue else { return }
            // 先记下开启时间再开启，分类队列重新开始时已经按新的时间过滤
            if isOn {
                UserDefaults.standard.set(
                    Date.now.timeIntervalSince1970, forKey: ClassificationPreferences.sinceKey(zone))
            }
            isIncluded.wrappedValue = isOn
            if !isOn {
                ClassificationPreferences.invalidateQueuedRequests()
                _ = try? database.cancelClassificationRequests(in: [zone])
            }
        }
    }

    private func preparePlan(reclassify: Bool, firstOffer: Bool = false) {
        guard !isPreparingPlan else { return }
        isPreparingPlan = true
        planError = false
        queuedCount = nil
        let zones = preferences.zones
        let ignored = ClipboardPolicy(userDefaults: .standard).ignoredApps
        let length = excerptLength
        Task {
            defer { isPreparingPlan = false }
            do {
                let plan = try await Self.makePlan(
                    database: database, zones: zones, ignoredApps: ignored,
                    excerptLength: length, reclassify: reclassify)
                guard isEnabled else { return }
                classificationPlan = plan
                isReclassifying = reclassify
                if firstOffer, plan.count == 0 {
                    hasOfferedBackfill = true
                    return
                }
                isConfirmingPlan = true
            } catch { planError = true }
        }
    }

    /// JV-10：用户回答了补分类的询问才算问过。确认框紧接着数据说明弹出时可能没有显示出来，
    /// 这时下次打开开关还会再问。
    private func didAnswerPlan() {
        if !isReclassifying { hasOfferedBackfill = true }
    }

    @concurrent private static func makePlan(
        database: AppDatabase, zones: Set<Zone>, ignoredApps: Set<String>, excerptLength: Int, reclassify: Bool
    ) async throws -> ClassificationPlan {
        try ClassificationPlan(
            database: database, zones: zones, ignoredApps: ignoredApps,
            reclassify: reclassify, excerptLength: excerptLength, categories: CategoryCatalog.stored().automatic)
    }

    private func enqueuePlan() {
        guard isEnabled, let classificationPlan else { return }
        isPreparingPlan = true
        let zones = preferences.zones
        let ignoredApps = ClipboardPolicy(userDefaults: .standard).ignoredApps
        let reclassify = isReclassifying
        // D-46：确认之后、写入之前关闭了开关或分类范围时放弃入队
        let epoch = ClassificationPreferences.requestEpoch()
        Task {
            defer { isPreparingPlan = false }
            do {
                queuedCount = try await Self.enqueue(
                    database: database, zones: zones, ignoredApps: ignoredApps,
                    reclassify: reclassify, ids: classificationPlan.ids, epoch: epoch)
                controller.apply()
            } catch { planError = true }
        }
    }

    @concurrent private static func enqueue(
        database: AppDatabase, zones: Set<Zone>, ignoredApps: Set<String>, reclassify: Bool, ids: [Item.ID],
        epoch: Int
    ) async throws -> Int {
        try database.enqueueClassification(
            zones: zones, ignoredApps: ignoredApps, reclassify: reclassify, ids: ids,
            isCurrent: { ClassificationPreferences.requestEpoch() == epoch })
    }

}

extension DecisionProvider {
    /// 服务的名称，不翻译。
    var name: String {
        switch self {
        case .typeSafe: "TypeSafe Jev"
        case .openAI: "OpenAI Decisions API"
        }
    }
}

extension ClassificationController.Status {
    /// JV-06：设置页和菜单栏中显示的状态。
    var title: LocalizedStringResource {
        switch self {
        case .off: "Off"
        case .notConfigured: "Not set up: add an API key"
        case .normal: "Working"
        case .invalidKey: "API key is invalid"
        case .rateLimited: "Too many requests, retrying later"
        case .offline: "Network unavailable, will continue when online"
        case .serviceError: "Service unavailable, retrying later"
        }
    }

    var color: Color {
        switch self {
        case .off, .notConfigured: .secondary
        case .normal: .green
        case .rateLimited, .offline, .serviceError: .orange
        case .invalidKey: .red
        }
    }

    /// U-08：与 SettingsStatusBadge 配套的状态符号。
    var systemImage: String {
        switch self {
        case .off: "pause.circle.fill"
        case .notConfigured: "key.fill"
        case .normal: "checkmark.circle.fill"
        case .rateLimited: "clock.fill"
        case .offline: "wifi.slash"
        case .serviceError, .invalidKey: "exclamationmark.triangle.fill"
        }
    }
}

extension ClassificationError {
    /// JV-03：测试连接失败的具体原因。
    var message: LocalizedStringResource {
        switch self {
        case .offline: "The network is unavailable."
        case .invalidKey: "The API key is invalid."
        case .rateLimited: "Too many requests. Try again later."
        case .server(let status): "The service isn't responding (HTTP \(status))."
        case .contextTooLong: "The request was too long."
        case .misconfigured(let status, _): "Check the model and server address (HTTP \(status))."
        case .badRequest(let status, _): "The service rejected the request (HTTP \(status))."
        case .refused: "The service declined to answer."
        case .invalidResponse: "The service's response wasn't understood. Check the server address."
        case .connectionFailed: "Couldn't connect to the server. Check the server address."
        }
    }
}
