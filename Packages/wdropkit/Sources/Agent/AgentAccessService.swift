import AgentProtocol
import Core
import Foundation
import Search
import Storage

public struct AgentAccessPolicy: Sendable, Equatable {
    public var isEnabled: Bool
    public var zones: Set<Zone>
    public var clipboardHours: Int
    public var mayWrite: Bool
    public var largeFileThreshold: Int64
    public var convertsReferencesWhenPinning: Bool
    public var excludedApps: Set<String>
    public var excludedCollections: Set<ItemCollection.ID>

    public init(
        isEnabled: Bool, zones: Set<Zone> = [.shelf, .library], clipboardHours: Int = 24, mayWrite: Bool = false,
        largeFileThreshold: Int64 = 1_073_741_824, convertsReferencesWhenPinning: Bool = true,
        excludedApps: Set<String> = [], excludedCollections: Set<ItemCollection.ID> = []
    ) {
        self.isEnabled = isEnabled
        self.zones = zones
        self.clipboardHours = clipboardHours
        self.mayWrite = mayWrite
        self.largeFileThreshold = largeFileThreshold
        self.convertsReferencesWhenPinning = convertsReferencesWhenPinning
        self.excludedApps = excludedApps
        self.excludedCollections = excludedCollections
    }

    public init(userDefaults defaults: UserDefaults) {
        typealias Key = Preferences.Key
        var zones: Set<Zone> = []
        if defaults.bool(forKey: Key.agentReadsShelf) { zones.insert(.shelf) }
        if defaults.bool(forKey: Key.agentReadsLibrary) { zones.insert(.library) }
        if defaults.bool(forKey: Key.agentReadsClipboard) { zones.insert(.clipboard) }
        let thresholdMB = min(
            max(0, defaults.object(forKey: Key.largeFileThresholdMB) as? Int ?? 1_024), Int(Int64.max / 1_048_576))
        let ignored = defaults.stringArray(forKey: Key.clipboardIgnoredApps) ?? Preferences.defaultIgnoredApps
        let excludedApps = defaults.stringArray(forKey: Key.agentExcludedApps) ?? []
        let excludedCollections = defaults.stringArray(forKey: Key.agentExcludedCollections) ?? []
        self.init(
            isEnabled: defaults.bool(forKey: Key.agentAccessEnabled) && defaults.bool(forKey: Key.agentAccessExplained),
            zones: zones,
            clipboardHours: defaults.integer(forKey: Key.agentClipboardHours),
            mayWrite: defaults.bool(forKey: Key.agentMayWrite),
            largeFileThreshold: Int64(thresholdMB) * 1_048_576,
            convertsReferencesWhenPinning: defaults.bool(forKey: Key.pinConvertsReferences),
            excludedApps: Set(ignored + excludedApps),
            excludedCollections: Set(excludedCollections.compactMap(UUID.init(uuidString:))))
    }

    func limited(by access: AgentClientAccess?) -> Self {
        guard let access else { return self }
        var policy = self
        policy.zones.formIntersection(access.readZones)
        policy.mayWrite = policy.mayWrite && access.mayWrite
        return policy
    }

    func visibility(at date: Date) -> AgentItemVisibility {
        let hours = [0, 1, 24, 168].contains(clipboardHours) ? clipboardHours : 24
        return AgentItemVisibility(
            zones: zones, clipboardSince: hours == 0 ? nil : date.addingTimeInterval(-Double(hours) * 3_600),
            excludedApps: excludedApps, excludedCollections: excludedCollections)
    }
}

/// MC-10 through MC-20 and MC-70: authorize each call before accessing the store.
public struct AgentAccessService: Sendable {
    public typealias SessionDecision = @Sendable (AgentClientRecord.Decision) -> Void

    private let library: Library
    private let policy: @Sendable () -> AgentAccessPolicy
    private let categoryNames: @MainActor @Sendable () -> [String: [String]]
    private let requestApproval: @MainActor @Sendable (AgentClientRecord, SessionDecision?) async -> Void
    private let rateLimiter = AgentRateLimiter()

    public init(
        library: Library, policy: @escaping @Sendable () -> AgentAccessPolicy,
        categoryNames: @escaping @MainActor @Sendable () -> [String: [String]] = { [:] },
        requestApproval: @escaping @MainActor @Sendable (AgentClientRecord, SessionDecision?) async -> Void = { _, _ in
        }
    ) {
        self.library = library
        self.policy = policy
        self.categoryNames = categoryNames
        self.requestApproval = requestApproval
    }

    @concurrent
    public func handle(_ peer: AgentPeer, _ call: AgentToolCall) async -> AgentToolResult {
        let policy = policy()
        guard policy.isEnabled, library.isStorageAvailable, !Task.isCancelled else { return .failure(.unavailable) }
        let database = library.database
        let incoming = Self.clientRecord(peer, reported: call.client)
        let client: AgentClientRecord
        do {
            client = peer.sessionApproval == nil ? try database.noteAgentCall(incoming) : incoming
        } catch {
            return .failure(.unavailable)
        }

        let outcome: AgentToolOutcome
        if let seconds = await rateLimiter.retryAfter(for: peer.key, exporting: call.tool == .exportItemFile) {
            outcome = AgentToolOutcome(.failure(.rateLimited, retryAfter: seconds))
        } else {
            do {
                outcome = try await perform(call, for: client, peer: peer)
            } catch let error as AgentToolError {
                outcome = AgentToolOutcome(.failure(error))
            } catch {
                outcome = AgentToolOutcome(.failure(.unavailable))
            }
        }
        // Successful writes record activity in the same transaction as the item's mutation.
        if call.tool.isWrite, outcome.result.error == nil { return outcome.result }
        do {
            try database.recordAgentActivity(
                AgentActivityRecord(
                    clientKey: peer.key, clientName: client.displayName, tool: call.tool.rawValue,
                    outcome: outcome.result.error?.rawValue ?? "ok",
                    itemIDs: outcome.itemIDs))
        } catch {
            return outcome.result.error == nil ? .failure(.unavailable) : outcome.result
        }
        return outcome.result
    }

    @concurrent
    private func perform(_ call: AgentToolCall, for client: AgentClientRecord, peer: AgentPeer) async throws
        -> AgentToolOutcome
    {
        let session = peer.sessionApproval
        if (session == nil ? client.decision : session?.decision) == nil {
            let decide: SessionDecision?
            if let session {
                decide = { session.decide($0, displayName: client.displayName) }
            } else {
                decide = nil
            }
            await requestApproval(client, decide)
        }
        try Task.checkCancellation()
        let current = try authorizedPolicy(for: peer)
        if call.tool.isWrite, !current.mayWrite { throw AgentToolError.writeNotAllowed }

        let arguments = AgentArguments(call.arguments)
        let startedAt = Date.now
        let visibility = current.visibility(at: startedAt)
        let reads = AgentReadTools(library: library, visibility: visibility)
        let writes = AgentWriteTools(library: library, client: client, sessionApproval: session, policy: policy)
        let outcome: AgentToolOutcome
        switch call.tool {
        case .searchItems: outcome = try reads.search(arguments, categoryNames: await categoryNames())
        case .getItem: outcome = try reads.get(arguments)
        case .exportItemFile: outcome = try reads.export(arguments)
        case .listCollections: outcome = try reads.listCollections()
        case .addToShelf:
            return try writes.addToShelf(arguments, threshold: current.largeFileThreshold)
        case .pinToLibrary, .addToCollection:
            return try writes.pin(call.tool, arguments: arguments, access: current)
        case .setCategory:
            return try writes.setCategory(arguments, names: await categoryNames())
        }
        try Task.checkCancellation()
        let latest = try authorizedPolicy(for: peer)
        guard latest.visibility(at: startedAt) == visibility else {
            throw AgentToolError.zoneNotAllowed
        }
        return outcome
    }

    private func authorizedPolicy(for peer: AgentPeer) throws -> AgentAccessPolicy {
        let policy = policy()
        guard policy.isEnabled else { throw AgentToolError.unavailable }
        if let session = peer.sessionApproval {
            try Self.requireGrant(session.decision)
            return policy
        }
        let record = try library.database.agentClient(peer.key)
        try Self.requireGrant(record?.decision)
        return policy.limited(by: record?.access)
    }

    static func requireGrant(_ decision: AgentClientRecord.Decision?) throws {
        switch decision {
        case .allowed: return
        case .denied: throw AgentToolError.accessDenied
        case nil: throw AgentToolError.approvalRequired
        }
    }

    private static func clientRecord(_ peer: AgentPeer, reported: AgentClientInfo) -> AgentClientRecord {
        let name = reported.title ?? reported.name ?? ""
        let filtered = String(
            name.unicodeScalars.filter {
                $0.properties.generalCategory != .format && $0.properties.generalCategory != .control
            }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let display =
            filtered.isEmpty
            ? URL(filePath: peer.executablePath).lastPathComponent
            : String(filtered.prefix(80))
        return AgentClientRecord(
            clientKey: peer.key, displayName: display, signingIdentifier: peer.signingIdentifier,
            executablePath: peer.signingIdentifier == nil ? peer.executablePath : nil)
    }
}

actor AgentRateLimiter {
    private struct Entry {
        let time: ContinuousClock.Instant
        let exporting: Bool
    }

    private var entries: [String: [Entry]] = [:]

    func retryAfter(for key: String, exporting: Bool, now: ContinuousClock.Instant = .now) -> Int? {
        let cutoff = now - .seconds(60)
        entries = entries.filter { $0.value.last.map { $0.time > cutoff } == true }
        let recent = (entries[key] ?? []).filter { $0.time > cutoff }
        if recent.count >= 60, let oldest = recent.first {
            return secondsUntilExpiry(oldest, now: now)
        }
        if exporting {
            let exports = recent.filter(\.exporting)
            if exports.count >= 10, let oldest = exports.first {
                return secondsUntilExpiry(oldest, now: now)
            }
        }
        entries[key] = recent + [Entry(time: now, exporting: exporting)]
        return nil
    }

    private func secondsUntilExpiry(_ entry: Entry, now: ContinuousClock.Instant) -> Int {
        max(1, Int(now.duration(to: entry.time + .seconds(60)).components.seconds) + 1)
    }
}
