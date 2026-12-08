import Agent
import Core
import Observation
import SwiftUI

/// MC-50、U-09：向授权卡片说明当前开放的完整访问范围，与 `AgentAccessPolicy.visibility` 对齐（PRD-00 §4 原则 5）。
struct AgentApprovalScope: Equatable, Sendable {
    let readsShelf: Bool
    let readsLibrary: Bool
    let readsClipboard: Bool
    let clipboardHours: Int
    let mayWrite: Bool
    let excludedApps: Set<String>
    let excludedCollections: Set<ItemCollection.ID>

    init(
        readsShelf: Bool, readsLibrary: Bool, readsClipboard: Bool, clipboardHours: Int = 24, mayWrite: Bool,
        excludedApps: Set<String> = [], excludedCollections: Set<ItemCollection.ID> = []
    ) {
        self.readsShelf = readsShelf
        self.readsLibrary = readsLibrary
        self.readsClipboard = readsClipboard
        self.clipboardHours = clipboardHours
        self.mayWrite = mayWrite
        self.excludedApps = excludedApps
        self.excludedCollections = excludedCollections
    }

    var normalizedClipboardHours: Int {
        [0, 1, 24, 168].contains(clipboardHours) ? clipboardHours : 24
    }

    /// 返回新策略是否相比用户当前确认的范围扩大了任意读写权限（含剪贴板时间窗口拉长及排除名单缩小）。
    func isExpanded(comparedTo shown: AgentApprovalScope) -> Bool {
        if (readsShelf && !shown.readsShelf)
            || (readsLibrary && !shown.readsLibrary)
            || (readsClipboard && !shown.readsClipboard)
            || (mayWrite && !shown.mayWrite)
        {
            return true
        }
        if readsClipboard && shown.readsClipboard {
            let oldWindow = shown.normalizedClipboardHours
            let newWindow = normalizedClipboardHours
            if oldWindow != newWindow, newWindow == 0 || (oldWindow != 0 && newWindow > oldWindow) {
                return true
            }
        }
        if !shown.excludedApps.isSubset(of: excludedApps) { return true }
        if !shown.excludedCollections.isSubset(of: excludedCollections) { return true }
        return false
    }

    /// 返回两套策略逐项取更窄权限的交集，用于在混合收紧与扩大变化时保留已展示过的收紧基准。
    func intersected(with other: AgentApprovalScope) -> AgentApprovalScope {
        let narrowestHours: Int
        if readsClipboard && other.readsClipboard {
            let lhs = normalizedClipboardHours
            let rhs = other.normalizedClipboardHours
            if lhs == 0 {
                narrowestHours = rhs
            } else if rhs == 0 {
                narrowestHours = lhs
            } else {
                narrowestHours = min(lhs, rhs)
            }
        } else {
            narrowestHours = readsClipboard ? normalizedClipboardHours : other.normalizedClipboardHours
        }
        return AgentApprovalScope(
            readsShelf: readsShelf && other.readsShelf,
            readsLibrary: readsLibrary && other.readsLibrary,
            readsClipboard: readsClipboard && other.readsClipboard,
            clipboardHours: narrowestHours,
            mayWrite: mayWrite && other.mayWrite,
            excludedApps: excludedApps.union(other.excludedApps),
            excludedCollections: excludedCollections.union(other.excludedCollections))
    }
}

/// MC-50、MC-51：授权浮动卡片的实时状态，随权限变更或同 Agent 新请求到达即时刷新。
@Observable
final class AgentApprovalCardState {
    var scope: AgentApprovalScope
    var deadline: Date
    var scopeExpandedNotice = false

    init(scope: AgentApprovalScope, deadline: Date) {
        self.scope = scope
        self.deadline = deadline
    }
}

/// MC-50、MC-51、U-09：Agent 授权浮动卡片：未验证强警示、读写分离范围摘要与超时倒计时进度条。
struct AgentApprovalCard: View {
    let record: AgentClientRecord
    let sessionOnly: Bool
    let state: AgentApprovalCardState
    let totalTimeout: TimeInterval
    let decide: (AgentClientRecord.Decision) -> Void

    private var isVerified: Bool { record.signingIdentifier != nil }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let remaining = max(0, state.deadline.timeIntervalSince(context.date))
            let fraction = totalTimeout > 0 ? min(max(remaining / totalTimeout, 0), 1) : 0
            let secondsLeft = Int(ceil(remaining))

            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .top, spacing: 8) {
                    Label("\(record.displayName) wants to access wdrop", systemImage: "app.connected.to.app.below.fill")
                        .font(.headline)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !isVerified {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text("Unverified")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                    }
                }

                if let signature = record.signingIdentifier {
                    Text(verbatim: signature)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if let path = record.executablePath {
                    Text(verbatim: path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }

                // U-09：分别清晰列出可读区域与写入权限，避免混淆两套开关，并重申敏感条目不开放（D-77）。
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(readSummary)
                            .foregroundStyle(.secondary)
                        Text(
                            state.scope.mayWrite
                                ? "Can add and organize items"
                                : "Read-only (cannot add or edit)"
                        )
                        .foregroundStyle(state.scope.mayWrite ? .primary : .secondary)
                        exclusionSummary
                            .foregroundStyle(.tertiary)
                        Text("Sensitive items stay private")
                            .foregroundStyle(.tertiary)
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                if state.scopeExpandedNotice {
                    Label(
                        "Permissions expanded. Review and click Allow again.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Text("Times out in \(secondsLeft)s")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Deny") { decide(.denied) }
                        .accessibilityIdentifier("agent.approval.deny")
                    Button(sessionOnly ? "Allow for This Session" : "Allow") { decide(.allowed) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("agent.approval.allow")
                }
            }
            .padding(16)
            .padding(.bottom, 3)
            .frame(width: 380)
            .fixedSize(horizontal: true, vertical: true)
            .overlay(alignment: .bottom) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(0.08))
                        Rectangle()
                            .fill(isVerified ? Color.accentColor : Color.orange)
                            .frame(width: proxy.size.width * fraction)
                            .animation(.linear(duration: 0.25), value: fraction)
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .floatingCard(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(FloatingCard.shadowMargin)
        }
    }

    private var readSummary: String {
        var areas: [String] = []
        if state.scope.readsShelf { areas.append(String(localized: "Shelf")) }
        if state.scope.readsLibrary { areas.append(String(localized: "Library")) }
        if state.scope.readsClipboard {
            areas.append("\(String(localized: "Clipboard")) (\(clipboardRangeLabel))")
        }
        guard !areas.isEmpty else { return String(localized: "Can read: None") }
        let areaList = ListFormatter.localizedString(byJoining: areas)
        return String(localized: "Can read: \(areaList)")
    }

    private var clipboardRangeLabel: String {
        switch state.scope.normalizedClipboardHours {
        case 1: String(localized: "1 Hour")
        case 168: String(localized: "7 Days")
        case 0: String(localized: "All History")
        default: String(localized: "24 Hours")
        }
    }

    /// 直接使用 `Text(LocalizedStringKey)`，让 SwiftUI 正确解析 `^[...](inflect: true)` 复数语法。
    @ViewBuilder private var exclusionSummary: some View {
        let apps = state.scope.excludedApps.count
        let collections = state.scope.excludedCollections.count
        switch (apps, collections) {
        case (0, 0): Text("No app or collection exclusions")
        case (let a, 0): Text("Excluding ^[\(a) app](inflect: true)")
        case (0, let c): Text("Excluding ^[\(c) collection](inflect: true)")
        case (let a, let c):
            Text("Excluding ^[\(a) app](inflect: true) and ^[\(c) collection](inflect: true)")
        }
    }
}
