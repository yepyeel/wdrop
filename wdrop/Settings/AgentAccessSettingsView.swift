import Agent
import AgentProtocol
import AppKit
import Capture
import Core
import GRDB
import SwiftUI

struct AgentAccessSettingsView: View {
    @Bindable var access: AgentAccessController
    let isWindowOpen: Bool
    let onConfigurationSaved: () -> Void

    @AppStorage(Preferences.Key.agentReadsShelf) private var readsShelf = true
    @AppStorage(Preferences.Key.agentReadsLibrary) private var readsLibrary = true
    @AppStorage(Preferences.Key.agentReadsClipboard) private var readsClipboard = false
    @AppStorage(Preferences.Key.agentClipboardHours) private var clipboardHours = 24
    @AppStorage(Preferences.Key.agentMayWrite) private var mayWrite = false
    @State private var clients: [AgentClientRecord] = []
    @State private var activity: [AgentActivityEntry] = []
    @State private var excludedApps = AppExclusionList(key: Preferences.Key.agentExcludedApps)
    @State private var excludedCollections = AgentAccessPolicy(userDefaults: .standard).excludedCollections
    @State private var collections: [ItemCollection.Summary] = []

    var body: some View {
        SettingsForm(.agentAccess) {
            SettingsSection {
                SettingsToggle("Enable Agent Access", icon: "app.connected.to.app.below.fill", isOn: enabled)
                SettingsRow("Status", icon: "dot.radiowaves.left.and.right") {
                    // U-08：统一使用 SettingsStatusBadge 呈现接入状态。
                    SettingsStatusBadge(
                        title: accessStatusBadge.title, systemImage: accessStatusBadge.systemImage,
                        color: accessStatusBadge.color)
                }
            }

            SettingsSection("Read Access") {
                SettingsToggle("Shelf", icon: "tray", isOn: $readsShelf)
                SettingsToggle("Library", icon: "archivebox", isOn: $readsLibrary)
                SettingsToggle("Clipboard History", icon: "doc.on.clipboard", isOn: $readsClipboard)
                if readsClipboard {
                    SettingsPicker("Clipboard History Range", icon: "clock", selection: $clipboardHours) {
                        Text("1 Hour").tag(1)
                        Text("24 Hours").tag(24)
                        Text("7 Days").tag(168)
                        Text("All History").tag(0)
                    }
                }
            } footer: {
                if readsClipboard {
                    Text("Screenshots aren’t checked for sensitive content.")
                }
            }
            .disabled(!access.isEnabled)

            SettingsSection("Write Access") {
                SettingsToggle(
                    "Allow Agents to Add and Organize Items", icon: "square.and.pencil", isOn: $mayWrite)
            }
            .disabled(!access.isEnabled)

            SettingsSection("Agent Exclusions") {
                SettingsDisclosure("Excluded Apps") {
                    ForEach(excludedApps.bundleIDs, id: \.self) { bundleID in
                        ExcludedAppRow(bundleID: bundleID) { excludedApps.remove(bundleID) }
                    }
                    HStack {
                        Spacer()
                        Button("Add App") { excludedApps.chooseApps(prompt: "Exclude") }
                    }
                }
                if !collections.isEmpty {
                    SettingsDisclosure("Excluded Collections") {
                        ForEach(collections) { summary in
                            SettingsToggle(
                                title: Text(verbatim: summary.collection.name),
                                isOn: collectionExcluded(summary.id))
                        }
                    }
                }
            }

            AgentConnectionSettingsSection(
                isWindowOpen: isWindowOpen, onConfigurationSaved: onConfigurationSaved)

            SettingsSection("Agents") {
                if clients.isEmpty && access.activeSessionAuthorizations.isEmpty {
                    Text("No Agents Yet").foregroundStyle(.secondary)
                }
                ForEach(clients) { client in
                    let badge = decisionBadge(client.decision)
                    SettingsRow(
                        title: Text(verbatim: client.displayName),
                        description: Text(client.lastCallAt, format: .relative(presentation: .named))
                    ) {
                        SettingsStatusBadge(title: badge.title, systemImage: badge.systemImage, color: badge.color)
                        if client.decision == .allowed {
                            Button("Revoke Access") { access.setDecision(.denied, for: client) }
                        } else {
                            Button(client.decision == .denied ? "Restore Access" : "Allow") {
                                access.setDecision(.allowed, for: client)
                            }
                        }
                    }
                    .help(client.signingIdentifier ?? client.executablePath ?? client.displayName)
                    if client.decision == .allowed {
                        // MC-55：每个 Agent 的权限作为独立的行展开。
                        SettingsDisclosure("Permissions for \(client.displayName)") {
                            SettingsToggle("Shelf", isOn: agentReads(.shelf, client: client)).disabled(!readsShelf)
                            SettingsToggle("Library", isOn: agentReads(.library, client: client))
                                .disabled(!readsLibrary)
                            SettingsToggle("Clipboard History", isOn: agentReads(.clipboard, client: client))
                                .disabled(!readsClipboard)
                            SettingsToggle(
                                "Write Access",
                                isOn: Binding {
                                    mayWrite && (client.access?.mayWrite ?? true)
                                } set: { value in
                                    updateAccess(client) { $0.mayWrite = value }
                                }
                            )
                            .disabled(!mayWrite)
                        }
                    }
                }
                ForEach(access.activeSessionAuthorizations) { session in
                    SettingsRow(
                        title: Text(verbatim: session.displayName),
                        description: Text("Current Session · PID \(Int(session.processID))")
                    ) {
                        Button("Revoke Access") { access.revokeSessionAuthorization(session) }
                    }
                }
            }

            SettingsSection("Recent Agent Activity") {
                if activity.isEmpty {
                    Text("No Activity Yet").foregroundStyle(.secondary)
                }
                ForEach(activity) { entry in
                    let record = entry.record
                    let name =
                        record.clientName ?? clients.first { $0.clientKey == record.clientKey }?.displayName ?? ""
                    SettingsRow {
                        if let tool = AgentTool(rawValue: record.tool) {
                            Text(tool.displayTitle)
                        }
                        HStack(spacing: 6) {
                            Text(verbatim: name)
                            Text(record.occurredAt, format: .relative(presentation: .named))
                        }
                        .settingsDescription()
                    } control: {
                        let status = activityBadge(record.outcome)
                        SettingsStatusBadge(title: status.title, systemImage: status.systemImage, color: status.color)
                        if entry.items.count == 1, let item = entry.items.first {
                            activityItem(item)
                        } else if !entry.items.isEmpty {
                            Menu("Activity Items") {
                                ForEach(entry.items) { activityItem($0) }
                            }
                            .fixedSize()
                        }
                    }
                }
            } accessory: {
                if !activity.isEmpty {
                    Button("Clear Activity", role: .destructive) { try? access.database.clearAgentActivity() }
                }
            }
        }
        .alert("Allow Agent Access?", isPresented: $access.showsEnableDisclosure) {
            Button("Cancel", role: .cancel) {}
            Button("Enable") { access.confirmEnable() }
        } message: {
            Text(
                "wdrop shares data over a local connection. Agents may send what they read to their model services. By default they can read the Shelf and Library. Sensitive items stay private."
            )
        }
        .task(id: isWindowOpen) {
            guard isWindowOpen else { return }
            do {
                for try await records in access.database.observeAgentClients() { clients = records }
            } catch {
                // Closing the window cancels the observation.
            }
        }
        .task(id: isWindowOpen) {
            guard isWindowOpen else { return }
            do {
                for try await entries in access.database.observeAgentActivityEntries() { activity = entries }
            } catch {
                // Closing the window cancels the observation.
            }
        }
        .task(id: isWindowOpen) {
            guard isWindowOpen else { return }
            do {
                for try await summaries in access.database.observeCollections() { collections = summaries }
            } catch {}
        }
    }

    private var enabled: Binding<Bool> {
        Binding {
            access.isEnabled
        } set: {
            access.requestEnabled($0)
        }
    }

    private func collectionExcluded(_ id: ItemCollection.ID) -> Binding<Bool> {
        Binding {
            excludedCollections.contains(id)
        } set: { value in
            if value { excludedCollections.insert(id) } else { excludedCollections.remove(id) }
            UserDefaults.standard.set(
                excludedCollections.map(\.uuidString).sorted(), forKey: Preferences.Key.agentExcludedCollections)
        }
    }

    private func agentReads(_ zone: Zone, client: AgentClientRecord) -> Binding<Bool> {
        Binding {
            let globallyAllowed = AgentAccessPolicy(userDefaults: .standard).zones.contains(zone)
            return globallyAllowed && (client.access?.readZones.contains(zone) ?? true)
        } set: { value in
            updateAccess(client) { scope in
                if value { scope.readZones.insert(zone) } else { scope.readZones.remove(zone) }
            }
        }
    }

    private func updateAccess(_ client: AgentClientRecord, _ update: (inout AgentClientAccess) -> Void) {
        try? access.database.updateAgentAccess(for: client.clientKey, update)
    }

    @ViewBuilder private func activityItem(_ item: AgentActivityItem) -> some View {
        switch item.status {
        case .available(let title):
            Button {
                access.viewActivityItem(item.id)
            } label: {
                if title.isEmpty { Text("View Item") } else { Text(verbatim: title).lineLimit(1) }
            }
        case .deleted:
            Text("Deleted Item").foregroundStyle(.secondary)
        case .sensitive:
            Text("Sensitive Item").foregroundStyle(.secondary)
        }
    }

    private var accessStatusBadge: (title: LocalizedStringResource, systemImage: String, color: Color) {
        if !access.isEnabled { return ("Off", "pause.circle.fill", .secondary) }
        if access.hasStartError {
            return ("Couldn’t Start Agent Access", "exclamationmark.triangle.fill", .red)
        }
        if access.connectionCount == 0 { return ("Waiting for an Agent", "clock.fill", .orange) }
        return ("\(access.connectionCount) Connected", "checkmark.circle.fill", .green)
    }

    private func decisionBadge(
        _ decision: AgentClientRecord.Decision?
    ) -> (title: LocalizedStringResource, systemImage: String, color: Color) {
        switch decision {
        case .allowed: ("Allowed", "checkmark.circle.fill", .green)
        case .denied: ("Denied", "xmark.circle.fill", .red)
        case nil: ("Needs Approval", "exclamationmark.circle.fill", .orange)
        }
    }

    private func activityBadge(
        _ outcome: String
    ) -> (title: LocalizedStringResource, systemImage: String, color: Color) {
        if outcome == "ok" { return ("Completed", "checkmark.circle.fill", .green) }
        switch AgentToolError(rawValue: outcome) {
        case .approvalRequired: return ("Needs Approval", "exclamationmark.circle.fill", .orange)
        case .accessDenied, .writeNotAllowed, .zoneNotAllowed: return ("Denied", "xmark.circle.fill", .red)
        case .notFound, .fileUnavailable: return ("Unavailable", "questionmark.circle.fill", .secondary)
        case .rateLimited: return ("Rate Limited", "clock.fill", .orange)
        case .needsUser: return ("Needs Your Input", "person.fill.questionmark", .orange)
        default: return ("Failed", "exclamationmark.triangle.fill", .red)
        }
    }
}

extension AgentTool {
    fileprivate var displayTitle: LocalizedStringResource {
        switch self {
        case .searchItems: "Search Items"
        case .getItem: "Read Item"
        case .exportItemFile: "Export File"
        case .listCollections: "List Collections"
        case .addToShelf: "Add to Shelf"
        case .pinToLibrary: "Pin to Library"
        case .addToCollection: "Add to Collection"
        case .setCategory: "Set Category"
        }
    }
}
