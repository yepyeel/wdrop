import Agent
import AgentProtocol
import AppKit
import Core
import Observation
import Storage

/// MC-01、MC-50：App 持有监听的生命周期，设置页和菜单栏共用状态。
@Observable
final class AgentAccessController {
    let database: AppDatabase
    private let library: Library
    // Foundation supports sharing UserDefaults across threads. The service rechecks write permissions at commit.
    nonisolated(unsafe) private let defaults: UserDefaults
    @ObservationIgnored private var bridge: AgentBridgeServer?
    @ObservationIgnored private var authenticator: AgentPeerAuthenticator?
    @ObservationIgnored private lazy var approvals = AgentApprovalController { [weak self] client, decision in
        self?.setDecision(decision, for: client)
    }
    @ObservationIgnored private lazy var service = AgentAccessService(
        library: library,
        policy: { [weak self] in
            guard let self else { return AgentAccessPolicy(isEnabled: false) }
            return AgentAccessPolicy(userDefaults: self.defaults)
        },
        categoryNames: CategoryName.searchableNames,
        requestApproval: { [weak self] record, decideForSession in
            guard let self, !preparingUpdate else { return }
            await approvals.request(record, decideForSession: decideForSession)
        })
    private var preparingUpdate = false
    private(set) var isEnabled = false
    private(set) var hasStartError = false
    private(set) var connectionCount = 0
    private(set) var activeSessionAuthorizations: [AgentSessionAuthorization] = []
    var showsEnableDisclosure = false
    var onViewActivityItem: (Item) -> Void = { _ in }

    init(library: Library, defaults: UserDefaults = .standard) {
        database = library.database
        self.library = library
        self.defaults = defaults
        // MC-50、U-09：卡片展示与权限变更校验重读当前设置，与接入服务使用同一套完整可见范围。
        approvals.scopeProvider = {
            let policy = AgentAccessPolicy(userDefaults: defaults)
            return AgentApprovalScope(
                readsShelf: policy.zones.contains(.shelf), readsLibrary: policy.zones.contains(.library),
                readsClipboard: policy.zones.contains(.clipboard), clipboardHours: policy.clipboardHours,
                mayWrite: policy.mayWrite, excludedApps: policy.excludedApps,
                excludedCollections: policy.excludedCollections)
        }
    }

    var statusText: String {
        if !isEnabled { return String(localized: "Off") }
        if hasStartError { return String(localized: "Couldn’t Start Agent Access") }
        if connectionCount == 0 { return String(localized: "Waiting for an Agent") }
        return String(localized: "\(connectionCount) Connected")
    }

    func apply() {
        typealias Key = Preferences.Key
        let wasEnabled = isEnabled
        isEnabled = defaults.bool(forKey: Key.agentAccessEnabled) && defaults.bool(forKey: Key.agentAccessExplained)
        guard isEnabled else {
            if wasEnabled { stop() }
            return
        }
        guard !preparingUpdate, bridge == nil else { return }
        guard library.isStorageAvailable,
            let authenticator = AgentPeerAuthenticator(sessionAuthorizationsChanged: { [weak self] in
                Task { @MainActor [weak self] in self?.refreshSessionAuthorizations() }
            })
        else {
            hasStartError = true
            return
        }
        let service = self.service
        let server = AgentBridgeServer(
            socketURL: library.store.paths.root.appending(path: AgentBridgeClient.socketName),
            authorize: authenticator.authenticate,
            connectionsChanged: { [weak self] in
                Task { @MainActor [weak self] in self?.refreshConnections() }
            },
            handle: service.handle)
        do {
            try server.start()
            bridge = server
            self.authenticator = authenticator
            hasStartError = false
        } catch {
            hasStartError = true
        }
    }

    func requestEnabled(_ enabled: Bool) {
        if enabled && !defaults.bool(forKey: Preferences.Key.agentAccessExplained) {
            showsEnableDisclosure = true
            return
        }
        setEnabled(enabled)
    }

    func confirmEnable() {
        showsEnableDisclosure = false
        defaults.set(true, forKey: Preferences.Key.agentAccessExplained)
        setEnabled(true)
    }

    private func setEnabled(_ enabled: Bool) {
        typealias Key = Preferences.Key
        defaults.set(enabled, forKey: Key.agentAccessEnabled)
        apply()
    }

    func setDecision(_ decision: AgentClientRecord.Decision, for record: AgentClientRecord) {
        do {
            let previous = try database.agentClient(record.clientKey)?.decision
            try database.setAgentDecision(decision, for: record.clientKey)
            if decision == .denied, previous == .allowed { bridge?.cancelCalls(for: record.clientKey) }
        } catch {
            // An unsuccessful update leaves the previous decision in effect.
        }
        approvals.resolve(record.clientKey)
    }

    func revokeSessionAuthorization(_ session: AgentSessionAuthorization) {
        if authenticator?.revokeSessionAuthorization(session.id) == true {
            bridge?.cancelCalls(for: session.id)
            approvals.resolve(session.id)
        }
        refreshSessionAuthorizations()
    }

    func setApprovalPlacement(_ placement: @escaping () -> (NSScreen?, CGFloat?)) {
        approvals.placement = placement
    }

    func updateApprovalPlacement() { approvals.move() }

    func viewActivityItem(_ id: Item.ID) {
        if let item = try? database.itemForAgentActivity(id: id) { onViewActivityItem(item) }
    }

    func stop() {
        bridge?.stop()
        bridge = nil
        authenticator = nil
        activeSessionAuthorizations = []
        approvals.dismissAll()
        connectionCount = 0
        hasStartError = false
    }

    func prepareForUpdate() async {
        preparingUpdate = true
        approvals.dismissAll()
        await bridge?.suspendAndDrain()
    }

    func updateDidEnd() {
        guard preparingUpdate else { return }
        preparingUpdate = false
        bridge?.resumeAcceptingCalls()
        apply()
    }

    private func refreshConnections() {
        connectionCount = bridge?.connectionCount ?? 0
    }

    private func refreshSessionAuthorizations() {
        activeSessionAuthorizations = authenticator?.activeSessionAuthorizations ?? []
    }
}
