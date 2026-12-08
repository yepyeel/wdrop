import AppKit
import Core
import Storage

@main
struct AgentApprovalTests {
    private struct Failure: Error {
        let message: String
    }

    static func main() async throws {
        try verifyFirstEnable(
            folder: URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory).appending(path: "library"))
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let originalFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let originalKeyWindow = app.keyWindow
        let fixture = AgentClientRecord(
            clientKey: "fixture", displayName: "Fixture", signingIdentifier: "fixture", executablePath: nil)
        let approvals = AgentApprovalController(timeout: .seconds(2)) { _, _ in
            preconditionFailure("The test never clicks an approval button")
        }
        defer { approvals.dismissAll() }

        let request = Task { await approvals.request(fixture) }
        let panel = try await visiblePanel()
        let initialDeadline = try requireValue(approvals.activeCardDeadline, "Card should expose an initial deadline")
        try await Task.sleep(for: .milliseconds(80))
        let second = Task { await approvals.request(fixture) }
        try await Task.sleep(for: .milliseconds(20))
        let extendedDeadline = try requireValue(
            approvals.activeCardDeadline, "Card should keep deadline on second request")
        try check(
            extendedDeadline > initialDeadline,
            "A later request for the same Agent must extend the card countdown deadline")
        try check(visiblePanels.count == 1, "Requests for the same Agent should share one card")
        try check(panel.styleMask.contains(.nonactivatingPanel), "Approval must use a non-activating panel")
        try check(!panel.canBecomeKey && !panel.canBecomeMain, "Approval must never take keyboard focus")
        try check(panel.contentView?.acceptsFirstMouse(for: nil) == true, "Approval needs to accept the first click")
        try check(app.keyWindow === originalKeyWindow, "Showing the card changed the key window")
        try check(
            NSWorkspace.shared.frontmostApplication?.processIdentifier == originalFrontmost,
            "Showing the card changed the foreground app")
        let returnKey = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36)
        guard let returnKey else { throw Failure(message: "Could not create the test key event") }
        try check(!panel.performKeyEquivalent(with: returnKey), "Return must not approve or deny access")

        second.cancel()
        await second.value
        let revertedDeadline = try requireValue(
            approvals.activeCardDeadline, "Card should remain visible after cancelling the second request")
        try check(
            revertedDeadline == initialDeadline,
            "Cancelling the later request must shrink the countdown back to the earlier waiter")
        try check(panel.isVisible, "Cancelling one request should leave the other request's card visible")
        approvals.resolve(fixture.clientKey)
        await request.value
        try check(visiblePanels.isEmpty, "A decision must dismiss the card")
        await approvals.request(fixture)
        try check(visiblePanels.isEmpty, "The same Agent must not show a second card within one minute")

        try await verifyExpandedScopeRequiresReconfirmation()
        try await verifyStaleCardCallbackIsIgnored()

        let timeout = AgentApprovalController(timeout: .milliseconds(100)) { _, _ in
            preconditionFailure("An expired request must never become a decision")
        }
        await timeout.request(fixture)
        try check(visiblePanels.isEmpty, "A timeout must dismiss the card")
        print(
            "Agent disclosure, approval panel, focus, coalescing, cancellation, scope-guard, stale-callback, cooldown and timeout passed."
        )
    }

    private static func verifyExpandedScopeRequiresReconfirmation() async throws {
        let excludedCollection = UUID()
        var currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 24, mayWrite: false,
            excludedApps: ["com.example.secret"], excludedCollections: [excludedCollection])
        var decisions: [AgentClientRecord.Decision] = []
        let controller = AgentApprovalController(timeout: .seconds(5)) { _, decision in
            decisions.append(decision)
        }
        controller.scopeProvider = { currentScope }
        defer { controller.dismissAll() }

        let client = AgentClientRecord(
            clientKey: "scope-guard", displayName: "Scope Guard", signingIdentifier: "scope-guard", executablePath: nil)
        let waiter = Task { await controller.request(client) }
        _ = try await visiblePanel()
        try check(controller.activeCardScope == currentScope, "Card must start with initial 24h read-only scope")
        try check(!controller.activeCardShowsExpandedNotice, "Initial card should not show expanded notice")

        // 1. 混合变化（24h 只读 -> 1h 可写 -> 恢复为 24h 只读）：必须逐维度记住已展示的 1h 基准，恢复 24h 时仍拦截首次点击。
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 1, mayWrite: true,
            excludedApps: ["com.example.secret"], excludedCollections: [excludedCollection])
        controller.refreshScope()
        try check(controller.activeCardScope == currentScope, "Card must show mixed 1h + write scope")
        try check(controller.activeCardShowsExpandedNotice, "Enabling write while narrowing read must still warn")
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 24, mayWrite: false,
            excludedApps: ["com.example.secret"], excludedCollections: [excludedCollection])
        controller.refreshScope()
        try check(
            controller.activeCardShowsExpandedNotice,
            "Reverting write while re-expanding clipboard from 1h to 24h must keep warning")
        controller.submitActiveDecision(.allowed)
        try check(decisions.isEmpty, "Mixed narrow-then-re-expand must block first Allow")

        // 1b. 纯收紧范围（24h -> 1h）刷新卡片，再恢复到 24h：已展示的 1h 成为新基准，恢复到 24h 必须拦截首次点击。
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 1, mayWrite: false,
            excludedApps: ["com.example.secret"], excludedCollections: [excludedCollection])
        controller.refreshScope()
        try check(controller.activeCardScope == currentScope, "Card must show tightened 1h scope")
        try check(!controller.activeCardShowsExpandedNotice, "Tightening scope must not show expansion warning")
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 24, mayWrite: false,
            excludedApps: ["com.example.secret"], excludedCollections: [excludedCollection])
        controller.submitActiveDecision(.allowed)
        try check(decisions.isEmpty, "Re-expanding from tightened 1h back to 24h must block first Allow")
        try check(controller.activeCardShowsExpandedNotice, "Re-expanding from 1h to 24h must show warning")

        // 2. 通知先于点击到达（24h -> 全部历史）：refreshScope 先更新卡片，首次点击仍必须拦截。
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 0, mayWrite: false,
            excludedApps: ["com.example.secret"], excludedCollections: [excludedCollection])
        controller.refreshScope()
        try check(controller.activeCardScope == currentScope, "Card must reflect expanded clipboard window immediately")
        try check(controller.activeCardShowsExpandedNotice, "Expanding clipboard window must show notice")
        controller.submitActiveDecision(.allowed)
        try check(decisions.isEmpty, "First Allow after notification-first expansion must not grant immediately")

        // 3. 单独移除一个排除的 App：必须独立触发拦截。
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 0, mayWrite: false,
            excludedApps: [], excludedCollections: [excludedCollection])
        controller.submitActiveDecision(.allowed)
        try check(decisions.isEmpty, "Removing an excluded app alone must block Allow until reconfirmed")

        // 4. 单独移除一个排除的集合：必须独立触发拦截。
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 0, mayWrite: false,
            excludedApps: [], excludedCollections: [])
        controller.submitActiveDecision(.allowed)
        try check(decisions.isEmpty, "Removing an excluded collection alone must block Allow until reconfirmed")

        // 5. 单独打开写入权限：必须独立触发拦截。
        currentScope = AgentApprovalScope(
            readsShelf: true, readsLibrary: true, readsClipboard: true, clipboardHours: 0, mayWrite: true,
            excludedApps: [], excludedCollections: [])
        controller.submitActiveDecision(.allowed)
        try check(decisions.isEmpty, "Enabling write alone must block Allow until reconfirmed")
        try check(controller.activeCardScope == currentScope, "Card must update to show the expanded scope")
        try check(controller.activeCardShowsExpandedNotice, "Card must warn that permissions expanded")

        // 6. 用户看到最新范围并再次点击允许时才放行。
        controller.submitActiveDecision(.allowed)
        controller.resolve(client.clientKey)
        await waiter.value
        try check(decisions == [.allowed], "Second Allow after reviewing expanded scope should grant")
    }

    private static func verifyStaleCardCallbackIsIgnored() async throws {
        var decisions: [(String, AgentClientRecord.Decision)] = []
        let controller = AgentApprovalController(timeout: .seconds(5)) { record, decision in
            decisions.append((record.clientKey, decision))
        }
        defer { controller.dismissAll() }

        let clientA = AgentClientRecord(
            clientKey: "agent-a", displayName: "Agent A", signingIdentifier: "agent-a", executablePath: nil)
        let clientB = AgentClientRecord(
            clientKey: "agent-b", displayName: "Agent B", signingIdentifier: "agent-b", executablePath: nil)
        let waiterA = Task { await controller.request(clientA) }
        _ = try await visiblePanel()
        let cardAID = try requireValue(controller.activeCardID, "Card A must have a unique card ID")

        let waiterB = Task { await controller.request(clientB) }
        try await Task.sleep(for: .milliseconds(20))
        waiterA.cancel()
        await waiterA.value
        _ = try await visiblePanel()
        let cardBID = try requireValue(controller.activeCardID, "Card B must replace Card A with a new card ID")
        try check(cardAID != cardBID, "Replacement card must receive a distinct card ID")

        // A 卡迟到的按钮回调绝不能批准当前正在展示的 B 卡。
        controller.submitDecision(.allowed, forCard: cardAID)
        try check(decisions.isEmpty, "Stale callback from Card A must never approve Card B")

        controller.submitDecision(.denied, forCard: cardBID)
        controller.resolve(clientB.clientKey)
        await waiterB.value
        try check(
            decisions.count == 1 && decisions[0].0 == "agent-b" && decisions[0].1 == .denied,
            "Current Card B callback should still work normally")
    }

    private static func verifyFirstEnable(folder: URL) throws {
        let suite = "com.yepyeel.wdrop.test.agent-approval.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(message: "Could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        Preferences.registerDefaults(in: defaults)
        let access = AgentAccessController(library: Library.open(at: AppPaths(root: folder)), defaults: defaults)
        access.apply()
        try check(!access.isEnabled, "Agent Access must start disabled")
        access.requestEnabled(true)
        try check(access.showsEnableDisclosure && !access.isEnabled, "Enable requires disclosure confirmation")
        access.showsEnableDisclosure = false
        try check(!defaults.bool(forKey: Preferences.Key.agentAccessEnabled), "Cancel must leave access disabled")
        access.requestEnabled(true)
        try check(access.showsEnableDisclosure, "Cancel must not remember the disclosure as confirmed")
        access.confirmEnable()
        try check(access.isEnabled && !access.showsEnableDisclosure, "Confirm must enable access")
        try check(access.hasStartError, "The unbundled test executable must exercise a failed listener start")
        access.requestEnabled(false)
        try check(!access.isEnabled && !access.hasStartError, "Turning off must reset a failed start")
        access.requestEnabled(true)
        try check(access.isEnabled && !access.showsEnableDisclosure, "Re-enabling should not show the disclosure")
        access.requestEnabled(false)
    }

    private static var visiblePanels: [NSWindow] {
        NSApp.windows.filter { $0.identifier?.rawValue == "agent-access-approval" && $0.isVisible }
    }

    private static func visiblePanel() async throws -> NSWindow {
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if let panel = visiblePanels.first { return panel }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure(message: "Approval did not show a card")
    }

    private static func check(_ passed: @autoclosure () -> Bool, _ message: String) throws {
        if !passed() { throw Failure(message: message) }
    }

    private static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(message: message) }
        return value
    }
}
