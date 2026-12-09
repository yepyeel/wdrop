import Core
import Darwin
import Foundation
import Security
import os

public struct AgentSessionAuthorization: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let processID: Int32
}

package final class AgentSessionApproval: Sendable {
    private struct Choice {
        var decision: AgentClientRecord.Decision?
        var displayName: String?
    }

    package let interpreter: String
    private let choice = OSAllocatedUnfairLock(initialState: Choice())
    private let changed: @Sendable () -> Void

    package init(interpreter: String, changed: @escaping @Sendable () -> Void = {}) {
        self.interpreter = interpreter
        self.changed = changed
    }

    package var decision: AgentClientRecord.Decision? { choice.withLock { $0.decision } }

    fileprivate var grantedName: String? {
        choice.withLock { $0.decision == .allowed ? ($0.displayName ?? interpreter) : nil }
    }

    package func decide(_ decision: AgentClientRecord.Decision, displayName: String? = nil) {
        let granted = choice.withLock { current in
            guard current.decision == nil else { return false }
            current = Choice(decision: decision, displayName: displayName)
            return decision == .allowed
        }
        if granted { changed() }
    }

    @discardableResult fileprivate func deny() -> Bool {
        let wasGranted = choice.withLock { current in
            let allowed = current.decision == .allowed
            current.decision = .denied
            return allowed
        }
        if wasGranted { changed() }
        return wasGranted
    }
}

/// Authenticate the helper using kernel peer credentials, then identify the process that launched
/// it. The names in MCP messages are display metadata only (MC-53, MC-54).
public struct AgentPeerAuthenticator: Sendable {
    private struct SigningIdentity {
        let team: String
        let identifier: String
    }

    private struct ProcessSnapshot: Equatable, Sendable {
        let id: pid_t
        let parent: pid_t
        let startedAtSeconds: UInt64
        let startedAtMicroseconds: UInt64

        var helperKey: String { "helper:\(id):\(startedAtSeconds):\(startedAtMicroseconds)" }

        init?(pid: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_pid == UInt32(pid)
            else { return nil }
            id = pid
            parent = pid_t(info.pbi_ppid)
            startedAtSeconds = info.pbi_start_tvsec
            startedAtMicroseconds = info.pbi_start_tvusec
        }
    }

    private final class SessionApprovals: Sendable {
        private struct Entry {
            let process: ProcessSnapshot
            let approval: AgentSessionApproval
            let exit: any DispatchSourceProcess
        }

        /// 条目里的进程退出监听不能跨线程传递，只在锁内读写，取消监听和拒绝旧授权放在锁外。
        private let entries = OSAllocatedUnfairLock<[pid_t: Entry]>(uncheckedState: [:])
        private let exitQueue = DispatchQueue(label: "wdrop.agent.session-exits")
        private let changed: @Sendable () -> Void

        init(changed: @escaping @Sendable () -> Void) { self.changed = changed }

        deinit {
            let remaining = entries.withLockUnchecked { current in
                let snapshot = Array(current.values)
                current.removeAll()
                return snapshot
            }
            for entry in remaining {
                entry.exit.cancel()
                entry.approval.deny()
            }
        }

        var authorizations: [AgentSessionAuthorization] {
            entries.withLockUnchecked { current in
                current.values.compactMap { entry in
                    entry.approval.grantedName.map {
                        AgentSessionAuthorization(
                            id: entry.process.helperKey, displayName: $0, processID: entry.process.id)
                    }
                }.sorted { $0.processID < $1.processID }
            }
        }

        func revoke(_ id: String) -> Bool {
            let approval = entries.withLockUnchecked { current in
                current.values.first { $0.process.helperKey == id && $0.approval.grantedName != nil }?.approval
            }
            return approval?.deny() ?? false
        }

        func approval(for helper: ProcessSnapshot, interpreter: String) -> AgentSessionApproval? {
            let (approval, previous): (AgentSessionApproval?, Entry?) = entries.withLockUnchecked { current in
                guard ProcessSnapshot(pid: helper.id) == helper else { return (nil, nil) }
                if let entry = current[helper.id], entry.process == helper, entry.approval.interpreter == interpreter {
                    return (entry.approval, nil)
                }
                let approval = AgentSessionApproval(interpreter: interpreter, changed: changed)
                let exit = DispatchSource.makeProcessSource(identifier: helper.id, eventMask: .exit, queue: exitQueue)
                exit.setEventHandler { [weak self, weak approval] in
                    if let approval { self?.ended(pid: helper.id, approval: approval) }
                }
                exit.activate()
                // The PID could have exited or been reused while registering the exit notification.
                guard ProcessSnapshot(pid: helper.id) == helper else {
                    exit.cancel()
                    return (nil, nil)
                }
                return (
                    approval,
                    current.updateValue(Entry(process: helper, approval: approval, exit: exit), forKey: helper.id)
                )
            }
            previous?.exit.cancel()
            previous?.approval.deny()
            return approval
        }

        private func ended(pid: pid_t, approval: AgentSessionApproval) {
            let entry = entries.withLockUnchecked { current -> Entry? in
                guard current[pid]?.approval === approval else { return nil }
                return current.removeValue(forKey: pid)
            }
            entry?.exit.cancel()
            entry?.approval.deny()
        }
    }

    private static let launchWrappers: Set<String> = [
        "/bin/bash", "/bin/sh", "/bin/zsh", "/usr/bin/arch", "/usr/bin/env", "/usr/bin/timeout",
    ]
    private static let sharedRuntimes: Set<String> = [
        "node", "npm", "npx", "bun", "bunx", "deno", "python", "python2", "python3",
        "ruby", "perl", "php", "java", "dotnet", "osascript", "bash", "sh", "zsh", "fish",
    ]

    private final class CompiledRequirement: @unchecked Sendable {
        let value: SecRequirement
        init(_ value: SecRequirement) { self.value = value }
    }

    private let requirement: CompiledRequirement
    private let sessionApprovals: SessionApprovals

    /// The signing team is read from this app bundle so development and distribution use the same
    /// check without hardcoding a signing account or weakening the requirement for Debug.
    public init?(appURL: URL = Bundle.main.bundleURL, sessionAuthorizationsChanged: @escaping @Sendable () -> Void = {})
    {
        var app: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &app) == errSecSuccess,
            let app,
            let identity = Self.signingIdentity(of: app),
            !identity.team.isEmpty,
            identity.team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) })
        else { return nil }
        let requirementText =
            "identifier \"wdrop-mcp\" and anchor apple generic and certificate leaf[subject.OU] = \"\(identity.team)\""
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &compiled) == errSecSuccess,
            let compiled
        else { return nil }
        requirement = CompiledRequirement(compiled)
        sessionApprovals = SessionApprovals(changed: sessionAuthorizationsChanged)
    }

    /// MC-52、MC-54: only grants for a still-running helper appear in Settings.
    public var activeSessionAuthorizations: [AgentSessionAuthorization] { sessionApprovals.authorizations }

    public func revokeSessionAuthorization(_ id: String) -> Bool { sessionApprovals.revoke(id) }

    public func authenticate(_ descriptor: Int32) -> AgentPeer? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid() else { return nil }

        var token = audit_token_t()
        var tokenSize = socklen_t(MemoryLayout<audit_token_t>.size)
        var pid: pid_t = 0
        var pidSize = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
            tokenSize == MemoryLayout<audit_token_t>.size,
            getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize) == 0,
            pid > 1
        else { return nil }

        let attributes = [kSecGuestAttributeAudit as String: Data(bytes: &token, count: Int(tokenSize))]
        guard let helper = Self.guest(attributes),
            SecCodeCheckValidity(helper, [], requirement.value) == errSecSuccess
        else { return nil }

        return identifyLauncher(of: pid)
    }

    private func identifyLauncher(of pid: pid_t) -> AgentPeer? {
        guard let helper = ProcessSnapshot(pid: pid) else { return nil }
        var child = helper
        var chain = [child]
        for _ in 0..<8 {
            guard child.parent > 1, let parent = ProcessSnapshot(pid: child.parent),
                let path = Self.executablePath(of: parent.id)
            else { return nil }
            chain.append(parent)
            if Self.launchWrappers.contains(path) {
                child = parent
                continue
            }

            let name = AgentClientRecord.interpreterName(at: path)
            let isSharedRuntime = Self.sharedRuntimes.contains(name)
            let script = isSharedRuntime ? AgentScriptIdentity.path(of: parent.id, interpreter: name) : nil
            let identity = isSharedRuntime ? nil : Self.validSigningIdentity(of: parent.id)
            // Recheck process generations and parent links after looking up their code and path.
            guard chain.allSatisfy({ ProcessSnapshot(pid: $0.id) == $0 }), Self.executablePath(of: parent.id) == path
            else { return nil }
            if let script {
                return AgentPeer(key: "script:\(name):\(script)", signingIdentifier: nil, executablePath: script)
            }
            if isSharedRuntime {
                // MC-54: only this running helper can reuse an ambiguous interpreter grant.
                guard let approval = sessionApprovals.approval(for: helper, interpreter: name) else { return nil }
                return AgentPeer(
                    key: helper.helperKey, executablePath: path, sessionApproval: approval)
            }
            if let identity {
                return AgentPeer(
                    key: "team:\(identity.team):\(identity.identifier)", signingIdentifier: identity.identifier,
                    executablePath: path)
            }
            return AgentPeer(key: "path:\(path)", signingIdentifier: nil, executablePath: path)
        }
        return nil
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    private static func validSigningIdentity(of pid: pid_t) -> SigningIdentity? {
        guard let code = guest([kSecGuestAttributePid as String: NSNumber(value: pid)]),
            SecCodeCheckValidity(code, [], nil) == errSecSuccess
        else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return signingIdentity(of: staticCode)
    }

    private static func guest(_ attributes: [String: Any]) -> SecCode? {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess
        else { return nil }
        return code
    }

    private static func signingIdentity(of code: SecStaticCode) -> SigningIdentity? {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
            let values = information as? [String: Any],
            let team = values[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
            let identifier = values[kSecCodeInfoIdentifier as String] as? String, !identifier.isEmpty
        else { return nil }
        return SigningIdentity(team: team, identifier: identifier)
    }
}
