import AppKit
import Capture
import SwiftUI
import UniformTypeIdentifiers

/// MC-03、MC-04: the rows show saved configuration, independently of an Agent's connection and approval.
struct AgentConnectionSettingsSection: View {
    let isWindowOpen: Bool
    let onConfigurationSaved: () -> Void

    @AppStorage("agentAccess.lastCopiedHelperPath") private var lastCopiedPath = ""
    @State private var statuses: [AgentSetupClient: AgentCLIConfiguration.Status] = [:]
    @State private var configuring: AgentSetupClient?
    @State private var installerSaveFailed = false

    private static let configuration = AgentCLIConfiguration(
        codexApp: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex"))

    var body: some View {
        SettingsSection("Connect via MCP") {
            clientRow("Claude Code", client: .claudeCode)
            clientRow("Codex", client: .codex)
            SettingsRow("Generic MCP Configuration", icon: "curlybraces") {
                Button("Copy") { copy(AgentSetupCommands.json) }
            }
            SettingsRow("Claude Desktop", icon: "macwindow") {
                Button("Save Installer") { saveDesktopInstaller() }
            }
        } footer: {
            if !lastCopiedPath.isEmpty && lastCopiedPath != AgentSetupCommands.path {
                Text("wdrop moved. Copy the configuration or save the installer again.")
            }
        }
        .alert("Couldn’t Save Installer", isPresented: $installerSaveFailed) {
            Button("OK", role: .cancel) {}
        }
        .task(id: isWindowOpen) {
            guard isWindowOpen else { return }
            for client in AgentSetupClient.allCases {
                let status = await Self.configuration.status(
                    for: client, name: AgentSetupCommands.name, helper: AgentSetupCommands.path,
                    previousHelper: UserDefaults.standard.string(forKey: pathKey(for: client)))
                guard !Task.isCancelled else { return }
                if configuring != client { setStatus(status, for: client) }
            }
        }
    }

    private func clientRow(_ title: LocalizedStringKey, client: AgentSetupClient) -> some View {
        SettingsRow(icon: "terminal") {
            Text(title)
            if client == .claudeCode {
                Text("All Projects for This User")
                    .settingsDescription()
                    .help("A project-specific entry may take precedence.")
            }
        } control: {
            HStack(spacing: 8) {
                if statuses[client]?.projectOverride == true {
                    Image(systemName: "exclamationmark.circle")
                        .accessibilityLabel("A project-specific entry may take precedence.")
                        .help("A project-specific entry may take precedence.")
                        .foregroundStyle(.secondary)
                }
                Button("Copy") { copy(AgentSetupCommands.command(for: client)) }
                if configuring == client || statuses[client] == nil {
                    ProgressView().controlSize(.small)
                } else {
                    clientAction(client)
                }
            }
        }
    }

    @ViewBuilder private func clientAction(_ client: AgentSetupClient) -> some View {
        switch statuses[client]?.state {
        case .configured:
            Label("Configured", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case .moved:
            Button("Update Configuration") { configure(client, update: true) }.disabled(configuring != nil)
        case .conflict:
            Text("Different Configuration").foregroundStyle(.secondary)
                .help("Review the existing wdrop entry in this client.")
        case .missingCLI:
            Text("CLI Not Found").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Couldn’t Configure")
                .help("Couldn’t Configure")
            setupButton(client)
        case .unconfigured, nil:
            setupButton(client)
        }
    }

    private func setupButton(_ client: AgentSetupClient) -> some View {
        Button("One-Click Setup") { configure(client, update: false) }.disabled(configuring != nil)
    }

    private func configure(_ client: AgentSetupClient, update: Bool) {
        guard configuring == nil else { return }
        configuring = client
        Task {
            let status = await Self.configuration.configure(
                client, name: AgentSetupCommands.name, helper: AgentSetupCommands.path,
                previousHelper: UserDefaults.standard.string(forKey: pathKey(for: client)), update: update)
            setStatus(status, for: client)
            configuring = nil
            if status.state == .configured { onConfigurationSaved() }
        }
    }

    private func setStatus(_ status: AgentCLIConfiguration.Status, for client: AgentSetupClient) {
        statuses[client] = status
        if status.state == .configured {
            UserDefaults.standard.set(AgentSetupCommands.path, forKey: pathKey(for: client))
        }
    }

    private func pathKey(for client: AgentSetupClient) -> String {
        "agentAccess.lastConfiguredHelperPath.\(client.rawValue)"
    }

    private func copy(_ command: String) {
        PasteboardWriter.writeString(command, to: .general, sourceBundleID: AppInfo.bundleIdentifier)
        lastCopiedPath = AgentSetupCommands.path
    }

    private func saveDesktopInstaller() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mcpb") ?? .data]
        panel.nameFieldStringValue = AgentSetupCommands.name + ".mcpb"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let path = AgentSetupCommands.path
        let name = AgentSetupCommands.name
        let version = AppInfo.version
        let description = String(localized: "Connect Claude Desktop to wdrop over a local MCP connection.")
        Task {
            do {
                try await AgentDesktopInstaller.write(
                    to: destination, name: name, version: version, description: description, helper: path)
                lastCopiedPath = path
            } catch {
                installerSaveFailed = true
            }
        }
    }
}
