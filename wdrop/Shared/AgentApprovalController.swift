import Agent
import AppKit
import Core
import SwiftUI

/// MC-50、MC-51：每个调用独立计时，同一 Agent 的等待共用一张浮动卡片。
final class AgentApprovalController {
    private struct Waiter {
        let clientKey: String
        let deadline: Date
        let continuation: CheckedContinuation<Void, Never>
        let timeout: Task<Void, Never>
    }

    private struct Request {
        let record: AgentClientRecord
        let decideForSession: AgentAccessService.SessionDecision?
    }

    private let timeout: Duration
    private let onDecision: (AgentClientRecord, AgentClientRecord.Decision) -> Void
    var placement: () -> (NSScreen?, CGFloat?) = { (nil, nil) }
    var scopeProvider: () -> AgentApprovalScope = {
        .init(readsShelf: true, readsLibrary: true, readsClipboard: false, mayWrite: false)
    }
    private var panel: FloatingPanel?
    private var host: ClickThroughView?
    private var active: AgentClientRecord?
    private var activeRequest: Request?
    private(set) var activeCardID: UUID?
    private var cardState: AgentApprovalCardState?
    /// 用户上次已知悉的范围；通知先于点击到达时，不提前覆盖它，确保首次点击仍拦截并要求再次确认。
    private var confirmedScope: AgentApprovalScope?
    private var needsScopeReconfirmation = false
    private var defaultsObserver: NSObjectProtocol?
    private var queued: [Request] = []
    private var waiters: [UUID: Waiter] = [:]
    private var lastShown: [String: ContinuousClock.Instant] = [:]

    var activeCardDeadline: Date? { cardState?.deadline }
    var activeCardScope: AgentApprovalScope? { cardState?.scope }
    var activeCardShowsExpandedNotice: Bool { cardState?.scopeExpandedNotice ?? false }

    init(
        timeout: Duration = .seconds(30),
        onDecision: @escaping (AgentClientRecord, AgentClientRecord.Decision) -> Void
    ) {
        self.timeout = timeout
        self.onDecision = onDecision
    }

    func request(_ record: AgentClientRecord, decideForSession: AgentAccessService.SessionDecision? = nil) async {
        guard !Task.isCancelled else { return }
        let now = ContinuousClock.now
        lastShown = lastShown.filter { $0.value + .seconds(60) > now }
        if active?.clientKey != record.clientKey, lastShown[record.clientKey] != nil { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                let timer = Task { [weak self, timeout] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.finish(id)
                }
                let duration = timeout.components
                let totalTimeout: TimeInterval = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
                let deadline = Date.now.addingTimeInterval(totalTimeout)
                waiters[id] = Waiter(
                    clientKey: record.clientKey, deadline: deadline, continuation: continuation, timeout: timer)
                if active?.clientKey == record.clientKey {
                    updateActiveDeadline()
                } else if !queued.contains(where: { $0.record.clientKey == record.clientKey }) {
                    queued.append(Request(record: record, decideForSession: decideForSession))
                }
                presentNext()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id) }
        }
    }

    func resolve(_ key: String) {
        queued.removeAll { $0.record.clientKey == key }
        for id in waiters.filter({ $0.value.clientKey == key }).keys {
            finish(id)
        }
    }

    func dismissAll() {
        queued.removeAll()
        for id in Array(waiters.keys) {
            finish(id)
        }
        closeCard()
    }

    private func finish(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume()
        if waiters.values.contains(where: { $0.clientKey == waiter.clientKey }) {
            if active?.clientKey == waiter.clientKey {
                updateActiveDeadline()
            }
            return
        }
        queued.removeAll { $0.record.clientKey == waiter.clientKey }
        if active?.clientKey == waiter.clientKey {
            closeCard()
            presentNext()
        }
    }

    /// MC-50、U-09：用户修改权限设置时同步更新当前卡片；按每个权限维度收紧基准，任一维度相对基准扩大即要求二次确认。
    func refreshScope() {
        guard let cardState, let previousConfirmed = confirmedScope else { return }
        let latest = scopeProvider()
        let narrowedBaseline = previousConfirmed.intersected(with: latest)
        let expanded = latest.isExpanded(comparedTo: narrowedBaseline)
        let changed =
            latest != cardState.scope || narrowedBaseline != previousConfirmed || expanded != needsScopeReconfirmation
        guard changed else { return }
        cardState.scope = latest
        self.confirmedScope = narrowedBaseline
        needsScopeReconfirmation = expanded
        cardState.scopeExpandedNotice = expanded
        move()
    }

    /// 处理指定卡片的允许/拒绝操作；丢弃过期卡片的迟到回调，且权限扩大后首次点击只确认提示不直接放行。
    func submitDecision(_ decision: AgentClientRecord.Decision, forCard cardID: UUID) {
        guard activeCardID == cardID, let active, let request = activeRequest,
            active.clientKey == request.record.clientKey
        else { return }
        if decision == .allowed, let cardState, let confirmedScope {
            let latest = scopeProvider()
            if needsScopeReconfirmation || latest.isExpanded(comparedTo: confirmedScope) {
                cardState.scope = latest
                self.confirmedScope = latest
                needsScopeReconfirmation = false
                cardState.scopeExpandedNotice = true
                move()
                return
            }
            if latest != cardState.scope {
                cardState.scope = latest
                self.confirmedScope = latest
            }
        }
        if let decideForSession = request.decideForSession {
            decideForSession(decision)
            resolve(request.record.clientKey)
        } else {
            onDecision(request.record, decision)
        }
    }

    func submitActiveDecision(_ decision: AgentClientRecord.Decision) {
        guard let activeCardID else { return }
        submitDecision(decision, forCard: activeCardID)
    }

    private func updateActiveDeadline() {
        guard let active, let cardState else { return }
        if let latest = waiters.values.filter({ $0.clientKey == active.clientKey }).map(\.deadline).max() {
            cardState.deadline = latest
        }
    }

    private func presentNext() {
        guard active == nil, !queued.isEmpty else { return }
        let request = queued.removeFirst()
        let record = request.record
        let cardID = UUID()
        active = record
        activeRequest = request
        activeCardID = cardID
        lastShown[record.clientKey] = .now
        let duration = timeout.components
        let totalTimeout: TimeInterval = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        let deadline =
            waiters.values.filter { $0.clientKey == record.clientKey }.map(\.deadline).max()
            ?? Date.now.addingTimeInterval(totalTimeout)
        let initialScope = scopeProvider()
        let state = AgentApprovalCardState(scope: initialScope, deadline: deadline)
        cardState = state
        confirmedScope = initialScope
        needsScopeReconfirmation = false
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshScope() }
        }
        let content = AgentApprovalCard(
            record: record, sessionOnly: request.decideForSession != nil, state: state, totalTimeout: totalTimeout
        ) { [weak self, cardID] decision in
            self?.submitDecision(decision, forCard: cardID)
        }
        let host = ClickThroughView(rootView: AnyView(content))
        let panel = FloatingPanel(canBecomeKey: false)
        panel.identifier = NSUserInterfaceItemIdentifier("agent-access-approval")
        panel.title = String(localized: "Agent Access")
        panel.contentView = host
        self.panel = panel
        self.host = host
        move()
        panel.orderFrontRegardless()
    }

    func move() {
        guard let panel, let host else { return }
        let (preferredScreen, bottomInset) = placement()
        guard let screen = preferredScreen ?? NSScreen.withMouse ?? NSScreen.main else { return }
        let size = host.fittingSize
        let inset = bottomInset ?? ToastController.restingBottomInset(on: screen)
        let y = min(screen.frame.minY + inset - FloatingCard.shadowMargin, screen.visibleFrame.maxY - size.height)
        panel.setFrame(
            NSRect(x: screen.visibleFrame.midX - size.width / 2, y: y, width: size.width, height: size.height),
            display: true)
        if panel.isVisible { panel.orderFrontRegardless() }
    }

    private func closeCard() {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
            self.defaultsObserver = nil
        }
        panel?.orderOut(nil)
        panel = nil
        host = nil
        active = nil
        activeRequest = nil
        activeCardID = nil
        cardState = nil
        confirmedScope = nil
        needsScopeReconfirmation = false
    }

    /// The panel never becomes key. Buttons still handle the first click.
    private final class ClickThroughView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}
